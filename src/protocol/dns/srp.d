module protocol.dns.srp;

version (srp):

import urt.array;
import urt.crypto.random;
import urt.crypto.ecdsa;
import urt.crypto.p256;
import urt.digest.sha;
import urt.endian;
import urt.inet;
import urt.log : Log;
import urt.mem;
import urt.time;
import urt.util : min;

import manager : g_app;

import protocol.dns.mdns;
import protocol.dns.message;

import router.iface;
import router.iface.endpoint;

nothrow @nogc:


// Devices that sleep, or whose link is no place for multicast, register their services here (RFC 9665), and this one
// advertises them where they are looked for.
struct SRPServer
{
nothrow @nogc:

    // Takes registrations from `mesh`, and advertises on `link` what has an address in the /64 `prefix`. Returns the port,
    // or 0. It is another one each time: a device registers again only with a server that has moved.
    ushort open(BaseInterface mesh, BaseInterface link, ref const ubyte[8] prefix)
    {
        ubyte[2] random = 0;
        crypto_random_bytes(random[]);
        ushort port = cast(ushort)(53535 + (random[].bigEndianToNative!ushort & 0x3FF));
        InetAddress local = InetAddress(IPv6Addr.any, port);
        _endpoint = udp_open(&local, null, &receive);
        _mesh = mesh;
        _link = link;
        _prefix = prefix;
        return _endpoint ? port : 0;
    }

    void close()
    {
        while (_clients)
            remove(&_clients);
        rearm();
        if (_endpoint)
            _endpoint.close();
        _endpoint = null;
    }

private:
    struct Service
    {
        Service* next;
        MDNSService* advert;
        MonoTime expires;
        MonoTime key_expires;
        Array!ubyte record;         // The instance name without the zone, after its length. While it is offered: port, length of
                                    // the TXT data, that data, then the first label of each subtype.
        bool stale;                 // the record has changed since it was advertised
        bool refused;               // another has the name; the client's next update tries again
    }

    // A client whose lease ran out has no addresses, and one of its services nothing after the name, but no other client can
    // have those names until the key's lease is over too.
    struct Client
    {
        Client* next;
        MDNSAdvert* advert;
        MDNSHost* host;
        Service* services;
        MonoTime expires;
        MonoTime key_expires;
        ubyte[64] key;
        Array!ubyte name;
        Array!ubyte addresses;
        Service* trial;             // the one that the publisher is asking after, alone so that no other has to share its fate
        bool host_on_trial;         // along with that one
        bool moved;                 // the addresses have changed since they were advertised
    }

    enum Result : ubyte
    {
        success = 0,
        malformed = 1,
        failed = 2,
        refused = 5,
        name_taken = 6,
    }

    enum uint max_lease = 7200;
    enum uint max_key_lease = 14 * 86_400;
    enum uint max_clients = 32;
    enum size_t max_addresses = 4;
    enum size_t max_services = 2048;    // bytes, of one client

    UDPEndpoint* _endpoint;
    BaseInterface _mesh;
    BaseInterface _link;
    Client* _clients;
    ubyte[8] _prefix;

    void receive(UDPEndpoint*, const(void)[] data, ref UDPReceiveInfo info)
    {
        const(ubyte)[] message = cast(const(ubyte)[])data;
        if (info.ingress !is _mesh || message.length < 12 || (message[2] & 0xF8) != 0x28)
            return;
        uint lease, key_lease;
        Result result = update(message, lease, key_lease, getTime());
        rearm();

        ubyte[35] reply = [0, 0, 0xA8, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, DNSType.OPT, 0x04, 0xD0, 0, 0, 0, 0, 0, 12, 0, lease_option, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0];
        reply[0 .. 2] = message[0 .. 2];
        reply[3] = result;
        reply[27 .. 31] = lease.nativeToBigEndian;
        reply[31 .. 35] = key_lease.nativeToBigEndian;
        _endpoint.sendto(reply[], info.source, _mesh);
    }

    // Takes all of an update or none of it.
    Result update(const(ubyte)[] message, out uint lease, out uint key_lease, MonoTime now)
    {
        DNSReader rd;
        if (!rd.open(message) || rd.validate() != message.length)
            return Result.malformed;
        Update u;
        ubyte[max_name] name = void;
        if (!read_update(message, u, name))
            return Result.refused;
        const(ubyte)[] host = in_zone(u.host);

        Client** at = &_clients;
        uint count;
        for (; *at && !wire_equal((*at).name[], host); at = &(*at).next)
            ++count;
        Client* c = *at;
        if (c && c.key[] != u.key)
            return Result.name_taken;
        if (!is_signed(message, u))
            return Result.refused;
        lease = min(u.lease, max_lease);
        key_lease = min(u.key_lease, max_key_lease);
        MonoTime expires = now + lease.seconds, key_expires = now + key_lease.seconds;
        if (!lease)
        {
            if (!c)
                return Result.success;
            if (!key_lease)
            {
                remove(at);
                return Result.success;
            }
            lapse(c);
            c.key_expires = key_expires;
            for (Service* s = c.services; s; s = s.next)
                s.key_expires = key_expires;
            return Result.success;
        }

        // what the update says, apart from what it leaves as it was
        Array!ubyte addresses;
        Service* fresh;
        scope (exit)
            free_services(fresh);
        Service** tail = &fresh;
        DNSRecord rec;
        size_t size;
        rd.open(message);
        rd.skip_questions();
        while (rd.more())
        {
            rd.record(rec);
            if (rec.section != DNSSection.authority)
                break;
            if (rec.type == DNSType.AAAA && message[rec.data .. rec.data + 8] == _prefix && addresses.length < 16 * max_addresses)
                addresses ~= message[rec.data .. rec.data + 16];
            if (rec.type != DNSType.ANY)
                continue;
            ubyte[max_name] full = void;
            const(ubyte)[] instance = name_in_zone(message, rec.name, full);
            if (wire_equal(instance, host))
                continue;
            for (Client* other = _clients; other; other = other.next)
            {
                if (other !is c && find(other.services, instance))
                    return Result.name_taken;
            }
            Service* s = *tail = alloc!Service();
            tail = &s.next;
            s.expires = expires;
            s.key_expires = key_expires;
            if (!read_service(message, instance, s.record))
                return Result.failed;
            size += s.record.length;
        }
        for (Service* s = c ? c.services : null; s; s = s.next)
        {
            if (!find(fresh, service_name(s)))
                size += s.record.length;
        }
        if (size > max_services || !c && count == max_clients)
            return Result.failed;

        if (!c)
        {
            c = alloc!Client();
            c.key = u.key[0 .. 64];
            c.name = host;
            c.next = _clients;
            _clients = c;
        }
        c.expires = expires;
        c.key_expires = key_expires;
        if (c.addresses[] != addresses[])
        {
            c.addresses = addresses[];
            c.moved = true;
        }
        while (fresh)
        {
            Service* s = fresh;
            fresh = s.next;
            Service* old = find(c.services, service_name(s));
            if (!old)
            {
                s.next = c.services;
                c.services = s;
                continue;
            }
            old.expires = s.expires;
            old.key_expires = s.key_expires;
            old.refused = false;
            if (old.record[] != s.record[])
            {
                old.record = s.record[];
                old.stale = true;
            }
            free(s);
        }
        advertise(c);
        return Result.success;
    }

    // Advertises what a client has registered. The publisher takes changes to what others can already find at once, but no name
    // while it asks after others: its answer calls this again.
    void advertise(Client* c)
    {
        bool offers;
        for (Service* s = c.services; s; s = s.next)
            offers |= is_offered(s);
        if (!offers || !c.addresses.length)
            return withdraw(c);

        if (!c.advert)
            c.advert = mdns.open(_link, &advert_event);
        InetAddress[max_addresses] addresses;
        size_t count = c.addresses.length / 16;
        foreach (i; 0 .. count)
            addresses[i] = InetAddress(load_ipv6(c.addresses[][16 * i .. 16 * i + 16]), 0);
        if (c.moved && mdns.update_host(c.host, addresses[0 .. count], record_ttl))
            c.moved = false;

        bool added;
        for (Service* s = c.services; s; s = s.next)
        {
            if (s is c.trial || s.refused || !s.advert && (c.trial || !is_offered(s)))
                continue;
            if (!is_offered(s))
            {
                mdns.remove(s.advert);
                s.advert = null;
                continue;
            }
            Offer o = Offer(s.record[]);
            if (s.advert)
            {
                if (s.stale && mdns.update_service(s.advert, o.port, o.txt, record_ttl) && mdns.set_subtypes(s.advert, o.subtypes[0 .. o.count]))
                    s.stale = false;
                continue;
            }
            if (!c.host)
            {
                c.host = mdns.add_host(c.advert, label(c.name[]), addresses[0 .. count], record_ttl);
                c.host_on_trial = true;
                c.moved = false;
            }
            // without a host of its own, the service would be this device's
            if (c.host)
                s.advert = mdns.add_service(c.advert, label(service_name(s)), o.type[0 .. o.type_length], c.host, o.port, o.txt, o.subtypes[0 .. o.count], record_ttl);
            s.stale = false;
            s.refused = !s.advert;
            if (s.advert)
            {
                c.trial = s;
                added = true;
            }
        }
        if (added && !mdns.publish(c.advert))
            end_trial(c);
    }

    // The publisher keeps none of what it was asking after.
    void end_trial(Client* c, bool refused = false)
    {
        if (!refused)
            mdns.cancel(c.advert);
        if (c.host_on_trial)
            c.host = null;
        c.host_on_trial = false;
        if (!c.trial)
            return;
        c.trial.advert = null;
        c.trial.refused = refused;
        c.trial = null;
    }

    void withdraw(Client* c)
    {
        mdns.close(c.advert);
        c.advert = null;
        c.host = null;
        c.trial = null;
        c.host_on_trial = false;
        for (Service* s = c.services; s; s = s.next)
            s.advert = null;
    }

    void advert_event(MDNSAdvert* advert, MDNSEvent event, MDNSHost* host, MDNSService* service)
    {
        Client* c = _clients;
        while (c && c.advert !is advert)
            c = c.next;
        if (!c)
            return;
        if (event == MDNSEvent.established)
        {
            c.trial = null;
            c.host_on_trial = false;
        }
        else
        {
            log.warning("a registered service cannot be advertised: its ", event == MDNSEvent.conflict ? "name is in use" : "link is gone");
            if (!host && !service)
                end_trial(c, true);
            for (Service* s = c.services; s; s = s.next)
            {
                if (host || service && s.advert is service)
                {
                    s.advert = null;
                    s.refused = true;
                }
            }
            if (host)
                return withdraw(c);
            mdns.remove(service);
        }
        advertise(c);
    }

    // Leaves of a client only its names.
    void lapse(Client* c)
    {
        withdraw(c);
        c.addresses.clear();
        for (Service* s = c.services; s; s = s.next)
            s.record.resize(1 + s.record[0]);
    }

    void remove(Client** at)
    {
        Client* c = *at;
        *at = c.next;
        mdns.close(c.advert);
        free_services(c.services);
        free(c);
    }

    static void free_services(Service* s)
    {
        while (s)
        {
            Service* next = s.next;
            free(s);
            s = next;
        }
    }

    void expire(MonoTime now)
    {
        for (Client** at = &_clients; *at; )
        {
            Client* c = *at;
            if (c.key_expires <= now)
            {
                remove(at);
                continue;
            }
            if (c.addresses.length && c.expires <= now)
                lapse(c);
            for (Service** p = &c.services; *p; )
            {
                Service* s = *p;
                if (is_offered(s) && s.expires <= now)
                    s.record.resize(1 + s.record[0]);
                if (is_offered(s) || s.key_expires > now)
                {
                    p = &s.next;
                    continue;
                }
                if (s is c.trial)
                    end_trial(c);
                mdns.remove(s.advert);
                *p = s.next;
                free(s);
            }
            advertise(c);
            at = &c.next;
        }
        rearm();
    }

    void rearm()
    {
        version (unittest)
            if (!g_app)
                return;
        g_app.cancel(&expire);
        MonoTime next;
        for (Client* c = _clients; c; c = c.next)
        {
            next = earlier(next, c.addresses.length ? c.expires : c.key_expires);
            for (Service* s = c.services; s; s = s.next)
                next = earlier(next, is_offered(s) ? s.expires : s.key_expires);
        }
        if (next)
            g_app.schedule(next, &expire);
    }

    static MonoTime earlier(MonoTime a, MonoTime b)
        => !a || b < a ? b : a;

    static const(ubyte)[] service_name(const(Service)* s)
        => s.record[][1 .. 1 + s.record[0]];

    static bool is_offered(const(Service)* s)
        => s.record.length > 1 + s.record[0];

    static inout(Service)* find(inout(Service)* s, const(ubyte)[] name)
    {
        while (s && !wire_equal(service_name(s), name))
            s = s.next;
        return s;
    }
}

private:

alias log = Log!"srp";

enum ubyte lease_option = 2;
enum ushort no_class = 254;         // takes one record away
static immutable ubyte[2] key_kind = [3, 13];   // for DNS, ECDSA P-256
enum size_t max_subtypes = 8;
enum size_t max_record = 1024;      // so that one always fits what the publisher sends
enum Duration record_ttl = 120.seconds;
static immutable ubyte[22] zone = cast(immutable(ubyte)[22])"\x07default\x07service\x04arpa\x00";

// what follows the name in the record of a service that is offered, and its type as text
struct Offer
{
nothrow @nogc:

    const(ubyte)[] txt;
    const(char)[][max_subtypes] subtypes;
    size_t count;
    size_t type_length;
    ushort port;
    char[max_name] type = void;

    this(const(ubyte)[] record)
    {
        const(ubyte)[] labels = record[2 + record[1] .. 1 + record[0]], rest = record[1 + record[0] .. $];
        type_length = labels.length - 1;
        type[0 .. type_length] = cast(const(char)[])labels[1 .. $];
        type[labels[0]] = '.';
        port = rest[0 .. 2][0 .. 2].bigEndianToNative!ushort;
        size_t at = 4 + rest[2 .. 4][0 .. 2].bigEndianToNative!ushort;
        txt = rest[4 .. at];
        for (; at < rest.length; at += 1 + rest[at])
            subtypes[count++] = label(rest[at .. $]);
    }
}

const(char)[] label(const(ubyte)[] name)
    => cast(const(char)[])name[1 .. 1 + name[0]];

IPv6Addr load_ipv6(const(ubyte)[] bytes)
{
    IPv6Addr a;
    foreach (i, ref s; a.s)
        s = bytes[i * 2 .. i * 2 + 2][0 .. 2].bigEndianToNative!ushort;
    return a;
}

// a name without the zone it ends in, or null
const(ubyte)[] in_zone(const(ubyte)[] name)
    => name.length > zone.length && wire_equal(name[$ - zone.length .. $], zone[]) ? name[0 .. $ - zone.length] : null;

// likewise, of the name at an offset
const(ubyte)[] name_in_zone(const(ubyte)[] message, size_t at, return ref ubyte[max_name] buffer)
    => in_zone(buffer[0 .. name_at(message, at, buffer[])]);

bool names(const(ubyte)[] message, size_t at, const(ubyte)[] name)
{
    ubyte[max_name] full = void;
    return wire_equal(name_in_zone(message, at, full), name);
}

bool is_subtype(const(ubyte)[] message, size_t at)
{
    ubyte[max_name] name = void;
    size_t length = name_at(message, at, name[]), second = 1 + name[0];
    return length >= second + 5 && wire_equal(name[second .. second + 5], cast(const(ubyte)[])"\x04_sub");
}

struct Update
{
    DNSRecord signature;
    const(ubyte)[] host;
    const(ubyte)[] key;
    uint lease;
    uint key_lease;
    size_t signed;                  // how much of the message comes before the signature
}

// Reads what an update says of itself and its host. Returns false unless every record belongs to an instruction that a server
// has to take, for one host (RFC 9665 3.3).
bool read_update(const(ubyte)[] message, out Update u, ref ubyte[max_name] host_name)
{
    ubyte[max_name] name = void, other = void;
    DNSReader rd;
    DNSQuestion q;
    rd.open(message);
    if (rd.count[DNSSection.question] != 1 || rd.count[DNSSection.answer] || !rd.question(q) || q.type != DNSType.SOA || q.class_ != DNSClass.IN || q.unicast ||
        !wire_equal(name[0 .. name_at(message, q.name, name[])], zone[]))
        return false;

    DNSRecord rec;
    bool leased;
    while (rd.more())
    {
        u.signed = rd.r.pos;
        rd.record(rec);
        if (rec.section != DNSSection.additional)
            continue;
        if (message[rec.name] != 0)
            return false;
        if (rec.type == DNSType.SIG && !rd.more())
            break;
        if (rec.type != DNSType.OPT || leased)
            return false;
        ByteReader r = ByteReader(message[0 .. rec.data + rec.length], rec.data);
        while (r.pos < r.buf.length)
        {
            const(ubyte)[] head = r.bytes(4);
            if (r.fail)
                return false;
            const(ubyte)[] value = r.bytes(head[2 .. 4][0 .. 2].bigEndianToNative!ushort);
            if (r.fail)
                return false;
            if (head[0 .. 2][0 .. 2].bigEndianToNative!ushort != lease_option)
                continue;
            if (leased || value.length != 4 && value.length != 8)
                return false;
            leased = true;
            u.lease = value[0 .. 4].bigEndianToNative!uint;
            u.key_lease = value[$ - 4 .. $][0 .. 4].bigEndianToNative!uint;
            if (u.key_lease < u.lease)
                return false;
        }
    }
    // for the whole message, by ECDSA P-256
    static immutable ubyte[8] fields = [0, 0, 13, 0, 0, 0, 0, 0];
    if (!leased || rec.section != DNSSection.additional || rec.type != DNSType.SIG || rec.class_ != DNSClass.ANY || rec.ttl || rec.length < 18 + 1 + 64 ||
        message[rec.data .. rec.data + 8] != fields)
        return false;
    u.signature = rec;
    u.host = host_name[0 .. name_at(message, rec.data + 18, host_name[])];
    const(ubyte)[] host = in_zone(u.host);
    if (!host.length || host.length != 1 + host[0])
        return false;

    rd.open(message);
    rd.skip_questions();
    while (rd.more())
    {
        rd.record(rec);
        if (rec.section != DNSSection.authority)
            break;
        const(ubyte)[] owner = name_in_zone(message, rec.name, name);
        const(ubyte)[] data = message[rec.data .. rec.data + rec.length];
        bool adds = rec.class_ == DNSClass.IN;
        if (!owner.length || rec.flush)
            return false;
        if (rec.type == DNSType.PTR)
        {
            // points a type, or a subtype, at an instance of it that this update describes
            const(ubyte)[] instance = name_in_zone(message, rec.data, other);
            if (is_subtype(message, rec.name))
                owner = owner[1 + owner[0] + 5 .. $];
            if (!instance.length || !wire_equal(owner, instance[1 + instance[0] .. $]) || count(message, instance, DNSType.ANY) != 1 ||
                (adds ? count(message, instance, DNSType.SRV) != 1 : rec.class_ != no_class))
                return false;
            continue;
        }
        if (rec.type == DNSType.ANY)
        {
            if (rec.class_ != DNSClass.ANY || rec.ttl || rec.length || count(message, owner, DNSType.ANY) != 1)
                return false;
            if (!wire_equal(owner, host) && !is_instance(owner))
                return false;
            continue;
        }
        if (!adds || count(message, owner, DNSType.ANY) != 1)
            return false;
        if (rec.type == DNSType.KEY)
        {
            // the one that signed the update, whatever it is on
            if (data.length != 68 || data[2 .. 4] != key_kind || u.key && data[4 .. 68] != u.key)
                return false;
            u.key = data[4 .. 68];
        }
        else if (wire_equal(owner, host) ? rec.type != DNSType.AAAA && rec.type != DNSType.A :
                 rec.type == DNSType.SRV ? !names(message, rec.data + 6, host) || count(message, owner, DNSType.TXT) != 1 || !count(message, owner, DNSType.PTR) :
                 rec.type != DNSType.TXT || count(message, owner, DNSType.SRV) != 1)
            return false;
    }
    return count(message, host, DNSType.ANY) == 1 && count(message, host, DNSType.KEY) == 1 && (!u.lease || count(message, host, DNSType.AAAA));
}

// how many records an update has of a type for a name, or of pointers from a service type to it
uint count(const(ubyte)[] message, const(ubyte)[] name, DNSType type)
{
    DNSReader rd;
    DNSRecord rec;
    uint n;
    rd.open(message);
    rd.skip_questions();
    while (rd.more())
    {
        rd.record(rec);
        bool pointer = type == DNSType.PTR;
        if (rec.type == type && rec.section == DNSSection.authority && !(pointer && (rec.class_ != DNSClass.IN || is_subtype(message, rec.name))))
            n += names(message, pointer ? rec.data : rec.name, name);
    }
    return n;
}

// whether a name is a label, then a type of two
bool is_instance(const(ubyte)[] name)
{
    size_t at;
    foreach (_; 0 .. 3)
    {
        if (at >= name.length)
            return false;
        at += 1 + name[at];
    }
    return at == name.length;
}

// Reads what an update says of a service instance, as SRPServer.Service keeps it. Returns false if that is too much.
bool read_service(const(ubyte)[] message, const(ubyte)[] name, ref Array!ubyte to)
{
    DNSReader rd;
    DNSRecord rec;
    const(ubyte)[] port, txt;
    size_t subtypes;
    to ~= cast(ubyte)name.length;
    to ~= name;
    foreach (pass; 0 .. 2)
    {
        rd.open(message);
        rd.skip_questions();
        while (rd.more())
        {
            rd.record(rec);
            if (rec.type == DNSType.PTR)
            {
                if (!pass || rec.class_ != DNSClass.IN || !is_subtype(message, rec.name) || !names(message, rec.data, name))
                    continue;
                ubyte[max_name] subtype = void;
                name_at(message, rec.name, subtype[]);
                to ~= subtype[0 .. 1 + subtype[0]];
                ++subtypes;
            }
            else if (rec.type == DNSType.SRV && names(message, rec.name, name))
                port = message[rec.data + 4 .. rec.data + 6];
            else if (rec.type == DNSType.TXT && names(message, rec.name, name))
                txt = message[rec.data .. rec.data + rec.length];
        }
        if (!port)
            return true;
        if (pass)
            break;
        to ~= port;
        to ~= nativeToBigEndian(cast(ushort)txt.length)[];
        to ~= txt;
    }
    return subtypes <= max_subtypes && to.length <= max_record;
}

// The signature covers its own record up to itself, then the message as it was without that record (RFC 2931 3.1).
bool is_signed(const(ubyte)[] message, ref const Update u)
{
    size_t start = u.signature.data, end = start + u.signature.length;
    ByteReader r = ByteReader(message, start + 18);
    if (!skip_name(r) || r.pos + 64 != end)
        return false;
    ubyte[12] header = message[0 .. 12];
    header[10 .. 12] = nativeToBigEndian(cast(ushort)(header[10 .. 12].bigEndianToNative!ushort - 1));
    SHA256Context sha;
    sha_init(sha);
    sha_update(sha, message[start .. start + 18]);
    sha_update(sha, u.host);
    sha_update(sha, header[]);
    sha_update(sha, message[12 .. u.signed]);
    P256Point point = void;
    point[0] = 4;
    point[1 .. 65] = u.key[];
    return ecdsa_p256_verify(point, sha_finalise(sha), message[r.pos .. end][0 .. 64]);
}


unittest
{
    import manager.base : CID, ObjectFlags;
    import manager.collection : Collection, collection_type_info;
    import router.iface.packet : QueuePolicy;

    static struct Request
    {
    nothrow @nogc:
        ubyte[1600] bytes;
        DNSWriter w;
        ubyte[32] secret;
        P256Point key;

        void begin(ubyte who)
        {
            secret = who;
            assert(p256_public_key(secret, key));
            w = DNSWriter(bytes[], 0x1234, 0x2800);
            w.question(zone[], DNSType.SOA, DNSClass.IN);
        }
        const(ubyte)[] name(const(char)[] relative)
        {
            __gshared ubyte[max_name] buffer;
            buffer[0 .. relative.length] = cast(const(ubyte)[])relative[];
            buffer[relative.length .. relative.length + zone.length] = zone[];
            return buffer[0 .. relative.length + zone.length];
        }
        void put(const(char)[] owner, DNSType type, ushort class_, scope const(ubyte)[] data, const(char)[] target = null)
        {
            size_t at = w.record(name(owner), type, class_, class_ == DNSClass.IN ? 7200 : 0);
            w.bytes(data);
            if (target)
                w.put_name(name(target));
            w.end_record(DNSSection.authority, at);
        }
        void service(const(char)[] instance, const(char)[] type, const(char)[] host, ushort port, scope const(ubyte)[] txt)
        {
            put(type, DNSType.PTR, DNSClass.IN, null, instance);
            put(instance, DNSType.ANY, DNSClass.ANY, null);
            ubyte[6] srv = 0;
            srv[4 .. 6] = port.nativeToBigEndian;
            put(instance, DNSType.SRV, DNSClass.IN, srv[], host);
            put(instance, DNSType.TXT, DNSClass.IN, txt);
        }
        const(ubyte)[] finish(const(char)[] host, scope const(ubyte)[] address, uint lease, uint key_lease = 86_400, ubyte algorithm = 13)
        {
            put(host, DNSType.ANY, DNSClass.ANY, null);
            if (address)
                put(host, DNSType.AAAA, DNSClass.IN, address);
            ubyte[68] rdata = void;
            rdata[0 .. 4] = nativeToBigEndian(0x0200_030D);
            rdata[4 .. 68] = key[1 .. 65];
            put(host, DNSType.KEY, DNSClass.IN, rdata[]);
            return seal(host, lease, key_lease, algorithm);
        }
        const(ubyte)[] seal(const(char)[] host, uint lease, uint key_lease, ubyte algorithm)
        {
            ubyte[12] option = [0, lease_option, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0];
            option[4 .. 8] = lease.nativeToBigEndian;
            option[8 .. 12] = key_lease.nativeToBigEndian;
            static immutable ubyte[1] root = 0;
            size_t at = w.record(root[], DNSType.OPT, 1232, 0);
            w.bytes(option[]);
            w.end_record(DNSSection.additional, at);

            ubyte[18] fields = 0;
            fields[2] = algorithm;
            SHA256Context sha;
            sha_init(sha);
            sha_update(sha, fields[]);
            sha_update(sha, name(host));
            sha_update(sha, w.message());
            ubyte[64] signature = void;
            assert(ecdsa_p256_sign(secret, sha_finalise(sha), signature));
            at = w.record(root[], DNSType.SIG, DNSClass.ANY, 0);
            w.bytes(fields[]);
            w.put_name(name(host), false);
            w.bytes(signature[]);
            w.end_record(DNSSection.additional, at);
            return w.message();
        }
    }

    enum light = "\x05light", operational = "\x07_matter\x04_tcp", first = "\x04A-01" ~ operational, second = "\x04A-02" ~ operational;
    static immutable ubyte[16] routable = [0xFD, 1, 2, 3, 4, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9];
    static immutable ubyte[16] mesh_local = [0xFD, 9, 9, 9, 9, 9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9];
    static immutable ubyte[4] txt = [3, 'T', '=', '1'];

    static class Link : BaseInterface
    {
        enum type_name = "srp-test-link";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Link, id, flags);
        }
        override int transmit(Packet*, MessageCallback, const(QueuePolicy)*)
            => -1;
    }

    static class Publisher : MDNSServer
    {
    nothrow @nogc:

        MonoTime* time;
        ubyte[1440] last;
        size_t length;

        ~this() {}
        this(CID id)
        {
            super(id);
        }

    protected:
        override const(char)[] device_name()
            => "this";
        override bool eligible(BaseInterface)
            => true;
        override bool join(BaseInterface)
            => true;
        override void leave(BaseInterface) {}
        override void wake(MonoTime) {}
        override MonoTime clock()
            => *time;
        override bool send(BaseInterface, ref const InetAddress, const(ubyte)[] message)
        {
            length = message.length;
            last[0 .. length] = message[];
            return true;
        }
    }

    MonoTime now = getTime();
    Publisher publisher = alloc!Publisher(Collection!MDNSServer().allocate_id("srp-test"));
    publisher.time = &now;
    mdns = typeof(mdns)(publisher);
    Link link = Collection!Link().create("srp-test");
    scope (exit)
    {
        link.destroy();
        mdns = typeof(mdns).init;
        free(publisher);
    }
    SRPServer server;
    server._link = link;
    server._prefix = routable[0 .. 8];
    scope (exit)
        server.close();
    uint lease, key_lease;
    Request q;

    void ask(const(ubyte)[] message, SRPServer.Result expected)
    {
        SRPServer.Result result = server.update(message, lease, key_lease, now);
        assert(result == expected);
    }
    // long enough to take a name and announce it, and then for an answer not to come too soon after
    void run()
    {
        foreach (_; 0 .. 100)
        {
            now += 50.msecs;
            mdns.tick(now);
        }
    }
    // whether another host on the link finds a record that starts with this
    bool resolves(const(char)[] name, DNSType type, scope const(ubyte)[] data = null)
    {
        ubyte[max_name] full = void;
        full[0 .. name.length] = cast(const(ubyte)[])name[];
        full[name.length .. name.length + 7] = cast(const(ubyte)[])"\x05local\x00";
        ubyte[512] query = void;
        DNSWriter w = DNSWriter(query[], 1, 0);
        w.question(full[0 .. name.length + 7], type, DNSClass.IN);
        InetAddress from = InetAddress(IPv6AddrLit!"fe80::99", mdns_port), to = InetAddress(mdns_address, mdns_port);
        run();
        publisher.length = 0;
        mdns.receive(w.message(), from, to, link, now);
        run();
        DNSReader rd;
        DNSRecord rec;
        if (!publisher.length)
            return false;
        rd.open(publisher.last[0 .. publisher.length]);
        rd.skip_questions();
        while (rd.more())
        {
            rd.record(rec);
            if (rec.type == type && rec.ttl && name_equal(rd.message, rec.name, full[0 .. name.length + 7]))
                return rd.message[rec.data .. rec.data + data.length] == data;
        }
        return false;
    }
    const(SRPServer.Service)* find(const(char)[] name)
        => SRPServer.find(server._clients.services, cast(const(ubyte)[])name);

    // a host and its service are taken, and only the address that others can reach
    q.begin(1);
    q.service(first, operational, light, 5540, txt[]);
    q.put("\x03_S5\x04_sub" ~ operational, DNSType.PTR, DNSClass.IN, null, first);
    q.put(light, DNSType.AAAA, DNSClass.IN, mesh_local[]);
    const(ubyte)[] message = q.finish(light, routable[], 9000);
    ask(message, SRPServer.Result.success);
    SRPServer.Client* c = server._clients;
    assert(c && !c.next && lease == 7200 && key_lease == 86_400 && c.addresses[] == routable[] && c.advert);
    static immutable ubyte[31] stored = cast(immutable(ubyte)[31])"\x12\x04A-01\x07_matter\x04_tcp\x15\xA4\x00\x04\x03T=1\x03_S5";
    assert(c.services.record[] == stored[] && !c.services.next);
    static immutable ubyte[6] port_5540 = [0, 0, 0, 0, 0x15, 0xA4], port_5541 = [0, 0, 0, 0, 0x15, 0xA5];
    assert(resolves(first, DNSType.SRV, port_5540[]) && resolves(first, DNSType.TXT, txt[]) && resolves(light, DNSType.AAAA, routable[]));

    // asking again extends the lease and leaves what is advertised alone
    MDNSAdvert* advert = c.advert;
    now += 100.seconds;
    ask(message, SRPServer.Result.success);
    assert(c.advert is advert && c.expires == now + 7200.seconds);

    // no part of it can be altered: what is not signed is the head of the signature's own record
    enum size_t unsigned_ = 11, signature = 18 + 6 + zone.length + 64;
    ubyte[1600] altered = void;
    for (size_t i = 0; i < message.length; i += 7)
    {
        if (i >= message.length - signature - unsigned_ && i < message.length - signature)
            continue;
        altered[0 .. message.length] = message[];
        altered[i] ^= 1;
        MonoTime before = c.expires;
        now += 1.seconds;
        server.update(altered[0 .. message.length], lease, key_lease, now);
        assert(server._clients is c && !c.next && c.expires == before && c.services.record[] == stored[]);
    }

    // what is signed is refused all the same, and whole, when a record of it is not part of an instruction, or is of another host
    MonoTime expires = c.expires;
    foreach (fault; 0 .. 13)
    {
        q.begin(1);
        if (fault == 8)
            q.w.question(zone[], DNSType.SOA, DNSClass.IN);
        q.service(second, operational, fault == 0 ? "\x05other" : light, 5541, txt[]);
        if (fault == 1)
            q.put("\x05other", DNSType.AAAA, DNSClass.IN, routable[]);
        else if (fault == 2)
            q.put("\x04A-03" ~ operational, DNSType.TXT, DNSClass.IN, txt[]);
        else if (fault == 3)
            q.put(operational, DNSType.PTR, DNSClass.IN, null, "\x04A-03" ~ operational);
        else if (fault == 4)
            q.put("\x04_hue\x04_tcp", DNSType.PTR, DNSClass.IN, null, second);
        else if (fault == 5)
            q.put(second, DNSType.ANY, DNSClass.ANY, null);
        else if (fault == 6)
            q.put(second, DNSType.A, DNSClass.IN, routable[0 .. 4]);
        else if (fault == 7)
        {
            ubyte[68] foreign = 5;
            foreign[2 .. 4] = key_kind;
            q.put(second, DNSType.KEY, DNSClass.IN, foreign[]);
        }
        else if (fault == 9)
            q.put(light, DNSType.ANY, DNSClass.ANY, null);
        // the last three lack a host, are signed in a way that the key is not for, and keep a name for less time than its use
        ask(fault == 10 ? q.seal(light, 7200, 7200, 13) : q.finish(light, routable[], 7200, fault == 12 ? 7199 : 7200, fault == 11 ? 8 : 13), SRPServer.Result.refused);
        assert(!c.next && !c.services.next && c.services.record[] == stored[] && c.advert is advert && c.expires == expires);
    }

    // one that can't be advertised leaves what is
    q.begin(1);
    q.service(first, operational, light, 5599, txt[]);
    foreach (i; 0 .. max_subtypes + 1)
    {
        char[9] subtype = "\x03_S0\x04_sub";
        subtype[3] = cast(char)('0' + i);
        char[9 + operational.length] owner = void;
        owner[0 .. 9] = subtype[];
        owner[9 .. $] = operational;
        q.put(owner[], DNSType.PTR, DNSClass.IN, null, first);
    }
    ask(q.finish(light, routable[], 7200), SRPServer.Result.failed);
    q.begin(1);
    ubyte[max_record] much = 0;
    q.service(first, operational, light, 5599, much[]);
    ask(q.finish(light, routable[], 7200), SRPServer.Result.failed);
    assert(c.services.record[] == stored[] && !c.services.next && c.expires == expires && resolves(first, DNSType.SRV, port_5540[]));

    // nor does one whose name another has on the link, which it gets once that has gone. What came with it goes ahead.
    void other_event(MDNSAdvert*, MDNSEvent, MDNSHost*, MDNSService*) {}
    MDNSAdvert* other = mdns.open(link, &other_event);
    InetAddress[1] elsewhere = [InetAddress(IPv6AddrLit!"fd01::1", 0)];
    static immutable ubyte[6] port_80 = [0, 0, 0, 0, 0, 80];
    assert(mdns.add_service(other, "A-02", "_matter._tcp", mdns.add_host(other, "other", elsewhere[], 120.seconds), 80, null, null, 120.seconds));
    mdns.publish(other);
    run();
    enum third = "\x04A-03" ~ operational, fourth = "\x04A-04" ~ operational;
    q.begin(1);
    foreach (name; [third, second, fourth])
        q.service(name, operational, light, 5541, txt[]);
    message = q.finish(light, routable[], 7200);
    foreach (_; 0 .. 2)
    {
        ask(message, SRPServer.Result.success);
        assert(resolves(second, DNSType.SRV, port_80[]) && resolves(first, DNSType.SRV, port_5540[]) && resolves(light, DNSType.AAAA, routable[]));
        assert(resolves(third, DNSType.SRV, port_5541[]) && resolves(fourth, DNSType.SRV, port_5541[]));
    }
    // nor does it matter to a host that is new as well
    server.expire(c.expires);
    assert(!c.advert && !resolves(third, DNSType.SRV) && !resolves(light, DNSType.AAAA));
    ask(message, SRPServer.Result.success);
    assert(resolves(second, DNSType.SRV, port_80[]) && resolves(light, DNSType.AAAA, routable[]));
    assert(resolves(third, DNSType.SRV, port_5541[]) && resolves(fourth, DNSType.SRV, port_5541[]));
    mdns.close(other);
    assert(!resolves(second, DNSType.SRV));
    ask(message, SRPServer.Result.success);
    assert(resolves(second, DNSType.SRV, port_5541[]) && c.advert);
    q.begin(1);
    q.service(first, operational, light, 5540, txt[]);
    foreach (name; [third, fourth])
    {
        q.put(operational, DNSType.PTR, no_class, null, name);
        q.put(name, DNSType.ANY, DNSClass.ANY, null);
    }
    ask(q.finish(light, routable[], 7200), SRPServer.Result.success);
    assert(resolves(first, DNSType.SRV, port_5540[]) && !resolves(third, DNSType.SRV) && !resolves(fourth, DNSType.SRV));
    advert = c.advert;

    // what others can already find is changed in place, and at once
    q.begin(1);
    q.service(first, operational, light, 5541, txt[0 .. 1]);
    static immutable ubyte[16] moved = [0xFD, 1, 2, 3, 4, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 10];
    ask(q.finish(light, moved[], 7200), SRPServer.Result.success);
    assert(resolves(first, DNSType.SRV, port_5541[]) && resolves(light, DNSType.AAAA, moved[]) && c.advert is advert);
    // and what changes while the publisher asks after the name, as soon as it has it
    server.expire(c.expires);
    assert(!c.advert && !resolves(first, DNSType.SRV) && !resolves(light, DNSType.AAAA));
    q.begin(1);
    q.service(first, operational, light, 5540, txt[]);
    ask(q.finish(light, moved[], 7200), SRPServer.Result.success);
    q.begin(1);
    q.service(first, operational, light, 5541, txt[]);
    ask(q.finish(light, routable[], 7200), SRPServer.Result.success);
    assert(resolves(first, DNSType.SRV, port_5541[]) && resolves(light, DNSType.AAAA, routable[]));

    // another that takes a name on the link gets it, until this client asks again
    q.begin(1);
    q.service(second, operational, light, 5541, txt[]);
    message = q.finish(light, routable[], 7200);
    ask(message, SRPServer.Result.success);
    run();
    foreach (name; [second, light])
    {
        ubyte[200] bytes = void;
        ubyte[max_name] owner = void;
        size_t length = name.length + 7;
        owner[0 .. name.length] = cast(const(ubyte)[])name[];
        owner[name.length .. length] = cast(const(ubyte)[])"\x05local\x00";
        bool host = name.length == light.length;
        foreach (_; 0 .. 60)
        {
            DNSWriter w = DNSWriter(bytes[], 0, 0x8400);
            size_t at = w.record(owner[0 .. length], host ? DNSType.AAAA : DNSType.SRV, 0x8001, 120);
            w.bytes(host ? moved[] : port_80[]);
            if (!host)
                w.put_name(owner[0 .. length]);
            w.end_record(DNSSection.answer, at);
            now += 50.msecs;
            mdns.receive(w.message(), InetAddress(IPv6AddrLit!"fe80::99", mdns_port), InetAddress(mdns_address, mdns_port), link, now);
            mdns.tick(now);
        }
        assert(!resolves(second, DNSType.SRV) && resolves(first, DNSType.SRV, port_5541[]) != host && resolves(light, DNSType.AAAA, routable[]) != host);
        ask(message, SRPServer.Result.success);
        assert(resolves(second, DNSType.SRV, port_5541[]) && resolves(light, DNSType.AAAA, routable[]));
    }

    // another service joins the first, and either goes by itself, but keeps its name
    now += 3600.seconds;
    ask(message, SRPServer.Result.success);
    assert(SRPServer.is_offered(find(first)) && SRPServer.is_offered(find(second)) && find(first).expires < find(second).expires);
    server.expire(find(first).expires);
    assert(find(first) && !SRPServer.is_offered(find(first)) && SRPServer.is_offered(find(second)) && c.advert);
    q.begin(1);
    q.put(operational, DNSType.PTR, no_class, null, second);
    q.put(second, DNSType.ANY, DNSClass.ANY, null);
    ask(q.finish(light, routable[], 7200), SRPServer.Result.success);
    assert(find(second) && !SRPServer.is_offered(find(second)) && !c.advert);

    // no name can be had with another key
    q.begin(2);
    ask(q.finish(light, routable[], 7200), SRPServer.Result.name_taken);
    Request rival;
    rival.begin(2);
    rival.service(second, operational, "\x05other", 5542, txt[]);
    message = rival.finish("\x05other", routable[], 7200);
    ask(message, SRPServer.Result.name_taken);
    assert(!c.next);

    // not even once its client is gone, until the lease of the key is over
    q.begin(1);
    ask(q.finish(light, null, 0, 90_000), SRPServer.Result.success);
    assert(server._clients is c && !c.addresses.length && key_lease == 90_000);
    ask(message, SRPServer.Result.name_taken);
    // nor when there are more clients than this has room for
    foreach (i; 0 .. SRPServer.max_clients)
    {
        char[3] host = "\x02d0";
        host[2] += i;
        q.begin(cast(ubyte)(10 + i));
        ask(q.finish(host[], routable[], 60, 60), i < SRPServer.max_clients - 1 ? SRPServer.Result.success : SRPServer.Result.failed);
    }
    ask(message, SRPServer.Result.name_taken);
    server.expire(now + 60.seconds);
    assert(server._clients is c && !c.next);
    server.expire(now + 89_999.seconds);
    ask(message, SRPServer.Result.name_taken);
    server.expire(now + 90_000.seconds);
    ask(message, SRPServer.Result.success);
    c = server._clients;
    assert(!c.next && c.key[] == rival.key[1 .. 65]);

    // one that is not heard from goes the same way, and one that asks for it goes at once
    server.expire(now + 7200.seconds);
    assert(server._clients is c && !c.advert && !c.addresses.length && !SRPServer.is_offered(c.services));
    q.begin(2);
    ask(q.finish("\x05other", null, 0, 0), SRPServer.Result.success);
    assert(!server._clients);
}
