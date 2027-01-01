module protocol.dns.mdns;

version (mdns):

import manager.features : has;

static if (has!"inet6"):

import urt.array;
import urt.endian : bigEndianToNative, nativeToBigEndian;
import urt.hash : fnv1a64;
import urt.inet;
import urt.lifetime : move;
import urt.log : Log;
import urt.mem;
import urt.mem.temp : talloc_array, tconcat;
import urt.meta : AliasSeq;
import urt.meta.nullable : Nullable;
import urt.string : MutableString, String, endsWith;
import urt.rand : rand;
import urt.time;
import urt.traits : is_trivial;

import manager : g_app;
import manager.base;
import manager.collection : Collection, CollectionType, collection_type_info;
import manager.console.command : CommandCompletionState, CommandState;
import manager.console.session : Session;
import manager.console.table : print_table, Table;
import manager.plugin;
import manager.system : system_hostname = hostname;

import protocol.dns.message;
import protocol.ip.address : address_generation, IPAddress, IPv6Address;

import router.iface;
import router.iface.endpoint : UDPEndpoint, UDPReceiveInfo, udp_open;

nothrow @nogc:


enum IPv6Addr mdns_address = IPv6AddrLit!"ff02::fb";
enum IPAddr mdns_address4 = IPAddrLit!"224.0.0.251";
enum ushort mdns_port = 5353;

enum MDNSEvent : ubyte
{
    established,
    conflict,
    failed
}

// A failed set's handles are freed when the handler returns; a withdrawn host or service stays valid until it is removed.
alias MDNSEventHandler = void delegate(MDNSAdvert* advert, MDNSEvent event, MDNSHost* host, MDNSService* service) nothrow @nogc;

// Names and PTR/SRV targets are expanded wire names. Copy retained bytes before returning.
// A null result ends the request. Its handle is already invalid at that point, and its link may have been destroyed.
// A handler may make and cancel requests. A new request starts with the next packet.
alias MDNSHandler = void delegate(const(MDNSResult)*) nothrow @nogc;

struct MDNSResult
{
    BaseInterface link;
    const(ubyte)[] name;
    const(ubyte)[] data;
    uint ttl;
    DNSType type;
    DNSSection section;
}

struct MDNSRequest
{
private:
    MDNSRequest* next;
    Question* question;
    MDNSHandler handler;
    ulong deadline;
}

struct MDNSAdvert
{
private:
    MDNSAdvert* next;
    LinkState* link;
    MDNSEventHandler on_event;
    uint next_probe;
    Phase phase;
    MDNSEvent outcome;
    ubyte probes_sent;
    bool device;
}

struct MDNSHost
{
    this(this) @disable;
private:
    Item item;
    Array!ubyte addrs; // 16 bytes each, with IPv4 as ::ffff:a.b.c.d
}

struct MDNSService
{
    this(this) @disable;
private:
    Item item;
    MDNSHost* host;
    Array!ubyte srv;
    Array!ubyte txt;
    Array!ubyte subtypes;
    Array!ulong subtype_sent;
}


__gshared Responder mdns;

struct MDNSModule
{
    mixin DeclareStaticModule!"protocol.mdns";
    static __gshared MDNSModule module_state;
nothrow @nogc:

    void init()
    {
        g_app.console.register_collection!MDNSServer();
        g_app.console.register_collection!MDNSEntry();
        g_app.console.register_command!(adverts, "adverts")("/protocol/mdns", &this);
        g_app.console.register_command!(browse, "browse")("/protocol/mdns", &this);
    }

    void update()
    {
        Collection!MDNSServer().update_all();
        Collection!MDNSEntry().update_all();
    }

    CommandState adverts(Session session)
    {
        Table table;
        table.add_column("name");
        table.add_column("interface");
        table.add_column("status");
        table.add_column("port", Table.TextAlign.right);
        table.add_column("host");
        mdns.list(table);
        return print_table(session, table);
    }

    CommandState browse(Session session, const(char)[] type, BaseInterface _interface, Nullable!Duration timeout)
    {
        ubyte[max_name] name = void;
        ByteWriter w = ByteWriter(name[]);
        BrowseState state = alloc!BrowseState(session);
        if (put_labels(w, type) && put_label(w, "local"))
        {
            w.put(0);
            state.request = mdns.request(w.data, DNSType.PTR, _interface, timeout ? timeout.value : browse_timeout, &state.result);
        }
        if (state.request)
            return state;
        free(state);
        session.write_line("Invalid service type or timeout");
        return null;
    }

private:

    void wake(MonoTime when)
    {
        g_app.cancel(&timer);
        if (when)
            g_app.schedule(when, &timer);
    }

    void timer(MonoTime)
    {
        mdns.tick(getTime());
    }
}


class MDNSServer : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("interfaces", interfaces),
                                 Prop!("hostname", hostname));
nothrow @nogc:

    enum type_name = "mdns-server";
    enum path = "/protocol/mdns/server";
    enum collection_id = CollectionType.mdns_server;
    enum singleton = true;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!MDNSServer, id, flags);
    }

    ~this() {}

    final inout(ObjectRef!BaseInterface)[] interfaces() inout pure
        => _interfaces[];

    final void interfaces(BaseInterface[] value...)
    {
        _interfaces.clear();
        foreach (iface; value)
            if (iface)
                _interfaces.emplaceBack(iface);
        mark_set!(typeof(this), "interfaces")();
        restart();
    }

    final ref const(String) hostname() const pure
        => _hostname;

    final const(char)[] hostname(String value)
    {
        if (value.length > 63)
            return "hostname exceeds 63 bytes";
        _hostname = value.move;
        mark_set!(typeof(this), "hostname")();
        restart();
        return null;
    }

protected:

    override const(char)[] status_detail() const pure
        => failure;

    override CompletionStatus startup()
    {
        active_name = _hostname.length ? _hostname : system_hostname;
        if (!active_name.length || active_name.length > 63)
        {
            failure = "mDNS hostname must contain 1 to 63 bytes";
            return CompletionStatus.error;
        }
        ep = open(InetAddress(IPv6Addr.any, mdns_port));
        ep4 = open(InetAddress(IPAddr.any, mdns_port));
        if (!ep && !ep4)
        {
            failure = "Cannot bind UDP port 5353";
            return CompletionStatus.error;
        }
        failure = null;
        addresses_seen = address_generation;
        mdns.start(this);
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (ep || ep4)
        {
            mdns.stop();
            if (ep)
                ep.close();
            if (ep4)
                ep4.close();
            ep = ep4 = null;
        }
        return CompletionStatus.complete;
    }

    override void update()
    {
        if (addresses_seen == address_generation)
            return;
        addresses_seen = address_generation;
        mdns.addresses_changed(getTime());
    }

    const(char)[] device_name()
        => active_name[];

    bool eligible(BaseInterface link)
    {
        if (!link.running || !link.link_up)
            return false;
        if (!_interfaces.length)
            return true;
        foreach (ref iface; _interfaces[])
            if (iface.get is link)
                return true;
        return false;
    }

    // IPv4 multicast names its link by one of our addresses there; without one this is about IPv6.
    bool join(BaseInterface link, IPAddr local)
        => local ? ep4 && ep4.join(mdns_address4, local) : ep && ep.join(mdns_address, link);

    void leave(BaseInterface link, IPAddr local)
    {
        if (local)
            ep4.leave(mdns_address4, local);
        else if (link)
            ep.leave(mdns_address, link);
    }

    bool send(BaseInterface link, ref const InetAddress dst, const(ubyte)[] message)
    {
        if (dst.family == AddressFamily.ipv6)
            return ep && ep.sendto(message, dst, link) == message.length;
        return ep4 && ep4.sendto(message, dst, link) == message.length;
    }

    void wake(MonoTime when)
    {
        MDNSModule.module_state.wake(when);
    }

    MonoTime clock()
        => getTime();

private:

    Array!(ObjectRef!BaseInterface) _interfaces;
    String _hostname;
    String active_name;
    const(char)[] failure;
    UDPEndpoint* ep;
    UDPEndpoint* ep4;
    uint addresses_seen;

    UDPEndpoint* open(InetAddress local)
    {
        UDPEndpoint* endpoint = udp_open(&local, null, &recv, null, true);
        if (!endpoint && !failure)
            log.error("cannot bind ", local);
        return endpoint;
    }

    void recv(UDPEndpoint*, const(void)[] data, ref UDPReceiveInfo info)
    {
        mdns.receive(cast(const(ubyte)[])data, info.source, info.destination, info.ingress, getTime());
    }
}

final class MDNSEntry : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("interface", iface),
                                 Prop!("instance", instance),
                                 Prop!("service-type", service_type),
                                 Prop!("port", port),
                                 Prop!("txt", txt));
nothrow @nogc:

    enum type_name = "mdns-service";
    enum path = "/protocol/mdns/service";
    enum collection_id = CollectionType.mdns_service;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!MDNSEntry, id, flags);
    }

    ~this() {}

    inout(BaseInterface) iface() inout pure
        => _iface;
    const(char)[] iface(BaseInterface value)
    {
        if (!value)
            return "interface cannot be null";
        _iface = value;
        mark_set!(typeof(this), "interface")();
        restart();
        return null;
    }

    ref const(String) instance() const pure
        => _instance;
    const(char)[] instance(String value)
    {
        if (value.length > 63)
            return "instance exceeds 63 bytes";
        _instance = value.move;
        mark_set!(typeof(this), "instance")();
        restart();
        return null;
    }

    ref const(String) service_type() const pure
        => _type;
    const(char)[] service_type(String value)
    {
        if (!value[].endsWith("._tcp") && !value[].endsWith("._udp"))
            return "service-type must end in ._tcp or ._udp";
        _type = value.move;
        mark_set!(typeof(this), "service-type")();
        restart();
        return null;
    }

    ushort port() const pure
        => _port;
    void port(ushort value)
    {
        _port = value;
        mark_set!(typeof(this), "port")();
        restart();
    }

    const(char)[][] txt() const
    {
        size_t n;
        for (size_t i = 0; i < _txt.length; i += 1 + _txt[i])
            ++n;
        auto list = talloc_array!(const(char)[])(n);
        size_t at;
        foreach (ref text; list)
        {
            text = cast(const(char)[])_txt[at + 1 .. at + 1 + _txt[at]];
            at += 1 + _txt[at];
        }
        return list;
    }
    const(char)[] txt(const(char)[][] value)
    {
        Array!ubyte wire;
        foreach (text; value)
        {
            if (text.length > 255)
                return "txt string exceeds 255 bytes";
            wire ~= cast(ubyte)text.length;
            wire ~= cast(const(ubyte)[])text;
        }
        _txt = wire.move;
        mark_set!(typeof(this), "txt")();
        restart();
        return null;
    }

protected:

    override bool validate() const pure
        => _iface && _type.length && _port;

    override CompletionStatus startup()
    {
        if (!_advert && !_lost)
        {
            _advert = mdns.open(_iface, &on_event);
            if (!mdns.add_service(_advert, _instance.length ? _instance[] : system_hostname[], _type[], null, _port, _txt[], null, service_ttl) || !mdns.publish(_advert))
            {
                _fail_reason = "invalid service";
                return CompletionStatus.error;
            }
        }
        if (!_settled && !_lost)
            return CompletionStatus.continue_;
        if (_outcome == MDNSEvent.established) // the server or the link may have gone since
            return mdns.settled(_advert) ? CompletionStatus.complete : CompletionStatus.continue_;
        _lost = false;
        _fail_reason = _outcome == MDNSEvent.conflict ? "this name is already in use" : "cannot announce this service";
        return CompletionStatus.error;
    }

    override CompletionStatus shutdown()
    {
        mdns.close(_advert);
        _advert = null;
        _settled = false;
        return CompletionStatus.complete;
    }

    override void update()
    {
        if (!mdns.settled(_advert))
            restart_deferred();
    }

private:

    ObjectRef!BaseInterface _iface;
    String _instance;
    String _type;
    Array!ubyte _txt;
    MDNSAdvert* _advert;
    ushort _port;
    MDNSEvent _outcome;
    bool _settled;
    bool _lost; // the name went while running; the next startup reports it and backs off

    void on_event(MDNSAdvert*, MDNSEvent event, MDNSHost*, MDNSService*)
    {
        _outcome = event;
        _settled = true;
        if (running && event != MDNSEvent.established)
        {
            _lost = true;
            restart_deferred();
        }
    }
}

private:

alias log = Log!"mdns";

enum Duration browse_timeout = 3.seconds;
enum uint probe_interval = 250;
enum uint join_retry = 30_000;
enum Duration rate_limit = 1.seconds;
enum uint device_ttl = 120;
enum Duration service_ttl = 4500.seconds;
enum ubyte probe_count = 3;
enum ubyte announce_count = 2;
enum size_t max_message = 1440;
enum size_t max_looped = 8192;
enum size_t max_addresses = 31;
enum size_t max_own_addresses = 16;
enum size_t max_subtypes = 32 - UnitIndex.subtype;

// Probes ask for unicast replies, except on a host: a program sharing the port could receive them instead.
version (UseInternalIPStack)
    enum ushort probe_class = DNSClass.IN | 0x8000;
else
    enum ushort probe_class = DNSClass.IN;

static immutable ubyte[] services_name = cast(immutable(ubyte)[])"\x09_services\x07_dns-sd\x04_udp\x05local\x00";
static immutable ubyte[] subtype_infix = cast(immutable(ubyte)[])"\x04_sub";
static immutable ubyte[1] empty_txt = [ 0 ];
static immutable ubyte[12] mapped_prefix = [ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF ];

enum ItemState : ubyte
{
    pending,
    probing,
    discarded,
    live,
    restarting,
    withdrawn
}

enum Kind : ubyte
{
    host,
    service
}

enum Phase : ubyte
{
    idle,
    waiting,
    probing,
    reported
}

enum Send : ubyte
{
    multicast,
    unicast,
    probe,
    goodbye,
    legacy
}

enum Free : ubyte
{
    all,
    unpublished,
    discarded
}

enum Match : ubyte
{
    question,
    known,
    response,
    same_host
}

enum UnitIndex : uint
{
    instance,
    services,
    srv,
    txt,
    subtype
}

enum uint services_ptr = 1u << UnitIndex.services;
enum uint srv_unit = 1u << UnitIndex.srv;
enum uint txt_unit = 1u << UnitIndex.txt;
enum uint shared_units = ~(srv_unit | txt_unit);
enum uint nsec_unit = 1u << 31; // of a host: the record that says which types it lacks
enum size_t nsec_index = 1;      // when it was sent; its addresses all go out together, as 0

struct Item
{
    Item* next;
    MDNSAdvert* pub;
    Array!ubyte name;
    uint ttl;
    uint answer;
    uint additional;
    uint written;
    uint deferred;
    uint announce_due;
    ItemState state;
    Kind kind;
    ubyte announcements;
    MDNSEvent report;
    ulong[UnitIndex.subtype] sent;  // full ticks: an idle record can outlive the millisecond clock.
}

struct Unit
{
    const(ubyte)[] owner;
    const(ubyte)[] data;
    DNSType type;
}

static assert(is_trivial!Unit);

enum ubyte family6 = 1, family4 = 2;

struct LinkState
{
nothrow @nogc:

    LinkState* next;
    BaseInterface object;
    Item* items;
    MDNSHost device;
    Array!ubyte looped; // each packet follows its length in two bytes
    IPAddr address4;
    uint deferred_due;
    uint zone;
    uint users;
    uint device_users;
    uint retry_due;
    uint check_due;
    bool deferred;
    bool joined6;
    bool joined4;
    bool retry;
    bool missed; // some packets didn't fit in `looped`
    ubyte checking; // the family that joined late, until our live names have been probed there
    ubyte checks;

    bool joined() const
        => joined6 || joined4;
}

struct KnownAnswer
{
    KnownAnswer* next;
    Array!ubyte data;
    ulong received;
    uint ttl;
    DNSType type;
}

struct Question
{
nothrow @nogc:

    LinkState* link;
    Array!ubyte name;
    KnownAnswer* known;
    uint users;
    uint due;
    uint interval;
    uint size;
    DNSType type;
    bool answered;

    bool matches(ref const DNSReader rd, ref const DNSRecord rec) const
        => (type == DNSType.ANY || type == rec.type) && name_equal(rd.message, rec.name, name[]);

    void reset(uint now)
    {
        while (known)
            forget(&known);
        due = jitter(now, 20, 101);
        interval = 1000;
    }

    void forget(KnownAnswer** slot)
    {
        KnownAnswer* a = *slot;
        *slot = a.next;
        size -= 12 + a.data.length;
        free(a);
    }

    void remember(DNSType type, const(ubyte)[] data, uint ttl, ulong ticks)
    {
        KnownAnswer** slot = &known;
        while (*slot && ((*slot).type != type || (*slot).data[] != data))
            slot = &(*slot).next;
        if (!ttl)
        {
            if (*slot)
                forget(slot);
            return;
        }
        if (!*slot)
        {
            // Bound retained data by what can fit in one known-answer section.
            if (size + 12 + data.length > max_message)
                return;
            *slot = alloc!KnownAnswer();
            (*slot).type = type;
            (*slot).data ~= data;
            size += 12 + data.length;
        }
        (*slot).ttl = ttl;
        (*slot).received = ticks;
    }
}

final class BrowseState : CommandState
{
nothrow @nogc:

    MDNSRequest* request;
    CommandCompletionState state = CommandCompletionState.in_progress;

    this(Session session)
    {
        super(session, null);
    }

    ~this()
    {
        mdns.cancel(request);
    }

    override CommandCompletionState update()
        => state;

    override void request_cancel()
    {
        mdns.cancel(request);
        request = null;
        state = CommandCompletionState.cancelled;
    }

    void result(const(MDNSResult)* r)
    {
        if (!r)
        {
            request = null;
            state = CommandCompletionState.finished;
            return;
        }
        MutableString!0 line, target;
        name_text(r.name, line);
        const(ubyte)[] data = r.data;
        line.append(' ', r.ttl);
        switch (r.type)
        {
            case DNSType.PTR:
                name_text(data, target);
                line.append(" PTR ", target[]);
                break;
            case DNSType.SRV:
                name_text(data[6 .. $], target);
                line.append(" SRV ", target[], ':', data[4 .. 6][0 .. 2].bigEndianToNative!ushort);
                break;
            case DNSType.A:
                if (data.length == 4)
                    line.append(" A ", IPAddr(data[0], data[1], data[2], data[3]));
                break;
            case DNSType.AAAA:
                IPv6Addr a;
                foreach (i, ref word; a.s)
                    word = data[i * 2 .. i * 2 + 2][0 .. 2].bigEndianToNative!ushort;
                line.append(" AAAA ", a);
                break;
            case DNSType.TXT:
                line ~= " TXT";
                while (data.length && data.length > data[0])
                {
                    line.append(" \"", cast(const(char)[])data[1 .. 1 + data[0]], '"');
                    data = data[1 + data[0] .. $];
                }
                break;
            default:
                line.append(" type ", ushort(r.type));
                break;
        }
        // Peers choose this text, and it must not drive the terminal.
        foreach (ref c; line)
            if (c < ' ' || c == 0x7F)
                c = '?';
        session.write_line(line[]);
    }
}

struct Responder
{
nothrow @nogc:

    // Zero timeout watches until cancelled. The caller owns expiry, including any TTL refresh.
    // A new listener needs a fresh query even if another listener has already seen the answer.
    MDNSRequest* request(const(ubyte)[] name, DNSType type, BaseInterface link, Duration timeout, MDNSHandler handler)
    {
        if (!link || !handler || !type || timeout.ticks < 0 || name.length < 2 || name.length > max_name)
            return null;
        size_t i;
        while (i < name.length && name[i] && name[i] <= 63)
            i += 1 + name[i];
        if (i + 1 != name.length || name[i])
            return null;

        sync_time();
        MDNSRequest* r = requests;
        while (r && (r.question.link.object !is link || r.question.type != type || !wire_equal(r.question.name[], name)))
            r = r.next;
        Question* q = r ? r.question : alloc!Question();
        if (!r)
        {
            q.link = acquire(link);
            q.name ~= name;
            q.type = type;
        }
        q.reset(now);
        ++q.users;
        r = alloc!MDNSRequest();
        r.question = q;
        r.handler = handler;
        r.deadline = timeout ? ticks + timeout.ticks : 0;
        r.next = requests;
        requests = r;
        rearm();
        return r;
    }

    void cancel(MDNSRequest* r)
    {
        if (!r)
            return;
        MDNSRequest** slot = &requests;
        while (*slot !is r)
            slot = &(*slot).next;
        *slot = r.next;
        if (following is r)
            following = r.next;
        if (current is r)
            current = null;
        Question* q = r.question;
        free(r);
        if (!--q.users)
        {
            release(q.link);
            while (q.known)
                q.forget(&q.known);
            free(q);
        }
        sync_time();
        rearm();
    }

    MDNSAdvert* open(BaseInterface link, MDNSEventHandler on_event)
    {
        if (!link || !on_event)
            return null;
        LinkState* ls = acquire(link);
        MDNSAdvert* p = alloc!MDNSAdvert();
        p.link = ls;
        p.on_event = on_event;
        p.next = adverts;
        adverts = p;
        return p;
    }

    void close(MDNSAdvert* p)
    {
        if (!p)
            return;
        sync_time();
        release_device(p);
        LinkState* ls = p.link;
        for (Item* it = ls.items; it; it = it.next)
            if (it.pub is p)
                retire(it);
        goodbye(ls);
        free_items(ls, p, null, Free.all);

        for (MDNSAdvert** pp = &adverts; *pp; pp = &(*pp).next)
        {
            if (*pp is p)
            {
                *pp = p.next;
                break;
            }
        }
        release(ls);
        free(p);
        rearm();
    }

    MDNSHost* add_host(MDNSAdvert* p, const(char)[] name, const(InetAddress)[] addrs, Duration ttl)
    {
        if (!p || addrs.length > max_addresses)
            return null;
        MDNSHost* h = alloc!MDNSHost();
        if (!local_name(h.item.name, name, null))
        {
            free(h);
            return null;
        }
        if (!append_addresses(h.addrs, addrs))
        {
            free(h);
            return null;
        }
        append(p, &h.item, Kind.host, ttl);
        return h;
    }

    MDNSService* add_service(MDNSAdvert* p, const(char)[] instance, const(char)[] type, MDNSHost* host, ushort port, const(ubyte)[] txt, const(const(char)[])[] subtypes, Duration ttl)
    {
        if (!p || !type.length)
            return null;
        LinkState* ls = p.link;
        if (!host)
            host = &ls.device;
        else if (host.item.pub !is p || host.item.state == ItemState.discarded || host.item.state == ItemState.withdrawn)
            return null;
        if (host !is &ls.device && !host.item.name.length)
            return null;
        MDNSService* s = alloc!MDNSService();
        if (!local_name(s.item.name, instance, type) || !subtype_labels(s, subtypes, s.subtypes))
        {
            free(s);
            return null;
        }
        s.subtype_sent.resize(subtypes.length);
        s.host = host;
        s.srv.resize(6);
        s.srv ~= host.item.name[];
        set_port(s, port);
        s.txt ~= txt.length ? txt : empty_txt[];
        if (host is &ls.device)
            ++ls.device_users;
        for (Item* it = ls.items; it; it = it.next)
        {
            if (same_type(it, s))
            {
                s.item.sent[UnitIndex.services] = it.sent[UnitIndex.services];
                break;
            }
        }
        append(p, &s.item, Kind.service, ttl);
        return s;
    }

    bool publish(MDNSAdvert* p)
    {
        if (!p || p.phase != Phase.idle)
            return false;
        sync_time();
        LinkState* ls = p.link;
        bool any;
        for (Item* it = ls.items; it; it = it.next)
        {
            if (it.pub !is p || it.state != ItemState.pending)
                continue;
            it.state = ItemState.probing;
            any = true;
            if (it.kind == Kind.service && service(it).host is &ls.device && ls.device.item.state != ItemState.live)
                p.device = true;
        }
        if (!any)
            return false;
        begin(p);
        rearm();
        return true;
    }

    void cancel(MDNSAdvert* p)
    {
        if (!p)
            return;
        sync_time();
        p.phase = Phase.idle;
        release_device(p);
        free_items(p.link, p, null, Free.unpublished);
        resume_prior(p);
        rearm();
    }

    bool update_host(MDNSHost* h, const(InetAddress)[] addrs, Duration ttl)
    {
        if (!h || !h.item.pub || !updatable(&h.item) || addrs.length > max_addresses)
            return false;
        sync_time();
        Array!ubyte fresh;
        if (!append_addresses(fresh, addrs))
            return false;
        set_addresses(h.item.pub.link, h, fresh, ttl_seconds(ttl));
        rearm();
        return true;
    }

    bool update_service(MDNSService* s, ushort port, const(ubyte)[] txt, Duration ttl)
    {
        if (!s || !updatable(&s.item))
            return false;
        if (!txt.length)
            txt = empty_txt[];
        if (!probe_fits(s, txt.length))
            return false;
        set_port(s, port);
        s.txt.clear();
        s.txt ~= txt;
        s.item.ttl = ttl_seconds(ttl);
        sync_time();
        announce(&s.item);
        rearm();
        return true;
    }

    bool set_subtypes(MDNSService* s, const(const(char)[])[] subtypes)
    {
        if (!s || !updatable(&s.item))
            return false;
        Array!ubyte fresh;
        if (!subtype_labels(s, subtypes, fresh))
            return false;
        Array!ulong sent;
        sent.resize(subtypes.length);
        uint gone;
        foreach (i, when; s.subtype_sent[])
        {
            size_t j = find_label(fresh[], label_at(s.subtypes[], i));
            if (j == size_t.max)
                gone |= 1u << (UnitIndex.subtype + i);
            else
                sent[][j] = when;
        }
        sync_time();
        if (s.item.state == ItemState.live)
        {
            s.item.answer = gone;
            goodbye(s.item.pub.link);
        }
        move(fresh, s.subtypes);
        move(sent, s.subtype_sent);
        announce(&s.item);
        rearm();
        return true;
    }

    void remove(MDNSHost* h)
        => remove(cast(Item*)h);

    void remove(MDNSService* s)
        => remove(cast(Item*)s);

    // False while its names wait for the server or the link, or are being checked.
    bool settled(const(MDNSAdvert)* p) const
        => p.phase == Phase.idle;

    void list(ref Table table)
    {
        for (LinkState* ls = links; ls; ls = ls.next)
        {
            for (Item* it = ls.items; it; it = it.next)
            {
                if (!it.name.length || (it is &ls.device.item && !ls.device_users))
                    continue;
                MutableString!0 text;
                name_text(it.name[], text);
                table.add_row();
                table.cell(text[]);
                table.cell(ls.object ? ls.object.name[] : "");
                table.cell(!ls.joined ? "waiting" : it.state == ItemState.live ? "announced" : it.state == ItemState.withdrawn ? "conflict" : "probing");
                if (it.kind != Kind.service)
                    continue;
                MDNSService* s = service(it);
                table.cell(tconcat(s.srv[][4 .. 6].bigEndianToNative!ushort));
                text.clear();
                name_text(s.srv[][6 .. $], text);
                table.cell(text[]);
            }
        }
    }

private:

    MDNSServer transport;
    LinkState* links;
    MDNSAdvert* adverts;
    MDNSRequest* requests;
    MDNSRequest* current;
    MDNSRequest* following;
    LinkState* hearing;
    ulong ticks;
    uint now;
    uint armed;
    bool scheduled;
    bool refresh;
    bool reports;

    version (UseInternalIPStack) {} else
    {
        static struct Echo
        {
            ulong hash;
            ulong sent;
            int adapter;
            bool v4;
        }

        Echo[32] echoes;
        uint next_echo;
    }

    LinkState* acquire(BaseInterface link)
    {
        LinkState* ls = links;
        while (ls && ls.object !is link)
            ls = ls.next;
        if (!ls)
        {
            ls = alloc!LinkState();
            ls.object = link;
            ls.zone = link.scope_id;
            ls.items = &ls.device.item;
            ls.device.item.ttl = device_ttl;
            configure(ls);
            link.subscribe(&link_signal);
            ls.next = links;
            links = ls;
        }
        ++ls.users;
        return ls;
    }

    void release(LinkState* ls)
    {
        if (--ls.users == 0)
        {
            for (LinkState** lp = &links; *lp; lp = &(*lp).next)
            {
                if (*lp is ls)
                {
                    *lp = ls.next;
                    break;
                }
            }
            if (BaseInterface link = ls.object)
            {
                link.unsubscribe(&link_signal);
                leave(ls);
            }
            if (hearing is ls)
                hearing = null;
            free(ls);
        }
    }

    void resume_prior(MDNSAdvert* p)
    {
        bool resume;
        for (Item* it = p.link.items; it; it = it.next)
        {
            if (it.pub !is p || it.state != ItemState.restarting)
                continue;
            resume = true;
            if (it.kind == Kind.service && service(it).host is &p.link.device)
                p.device = true;
        }
        if (resume)
            begin(p);
    }

    void begin(MDNSAdvert* p)
    {
        LinkState* ls = p.link;
        p.phase = Phase.waiting;
        if (!ls.object)
        {
            report(p, MDNSEvent.failed);
            return;
        }
        if (!ls.joined)
            return;
        if (p.device && ls.device.item.state == ItemState.pending)
        {
            ls.device.item.state = ItemState.probing;
            ls.device.addrs.clear();
            link_addresses(ls, ls.device.addrs);
        }
        p.phase = Phase.probing;
        p.probes_sent = 0;
        p.next_probe = jitter(now, 0, 250);

        bool conflict, fits = true;
        for (Item* it = ls.items; it; it = it.next)
        {
            if (!subject(p, it))
                continue;
            if (it !is &ls.device.item && taken(ls, it))
                conflict = true;
            if (it.kind == Kind.service)
                fits &= probe_fits(service(it), service(it).txt.length);
        }
        if (!fits || (p.device && ls.device.item.state == ItemState.withdrawn))
            report(p, MDNSEvent.failed);
        else if (conflict)
            report(p, MDNSEvent.conflict);
    }

    void remove(Item* it)
    {
        if (!it || !it.pub || it.state < ItemState.live)
            return;
        sync_time();
        LinkState* ls = it.pub.link;
        retire(it);
        goodbye(ls);
        free_items(ls, null, it, Free.all);
        rearm();
    }

    void start(MDNSServer server)
    {
        scheduled = false;
        transport = server;
        set_time(server.clock());
        for (LinkState* ls = links; ls; ls = ls.next)
            configure(ls);
        rearm();
    }

    void stop()
    {
        for (LinkState* ls = links; ls; ls = ls.next)
            suspend_link(ls);
        transport.wake(MonoTime());
        transport = null;
        scheduled = false;
        version (UseInternalIPStack) {} else
            echoes[] = Echo();
        sync_time();
        rearm();
    }

    void configure(LinkState* ls)
    {
        auto name = transport ? transport.device_name() : system_hostname[];
        ls.device.item.name.clear();
        local_name(ls.device.item.name, name, null);
        for (Item* it = ls.items; it; it = it.next)
        {
            if (it.kind == Kind.service && service(it).host is &ls.device)
            {
                MDNSService* s = service(it);
                s.srv.resize(6);
                s.srv ~= ls.device.item.name[];
            }
        }
        if (ls.object)
        {
            ls.address4 = link_address(ls.object);
            if (!join(ls))
                return;
            ls.zone = ls.object.scope_id;
            ask_again(ls);
        }
        for (MDNSAdvert* p = adverts; p; p = p.next)
            if (p.link is ls && p.phase == Phase.waiting)
                begin(p);
    }

    bool join(LinkState* ls)
    {
        if (!transport || !transport.eligible(ls.object))
            return false;
        if (!ls.joined6)
            ls.joined6 = transport.join(ls.object, IPAddr.any);
        if (!ls.joined4)
            ls.joined4 = ls.address4 && transport.join(ls.object, ls.address4);
        bool missing = !ls.joined6 || (ls.address4 && !ls.joined4);
        if (missing && !ls.retry)
            log.warning("cannot join multicast DNS over ", ls.joined6 ? "IPv4" : ls.joined4 ? "IPv6" : "IPv4 or IPv6", " on ", ls.object.name);
        ls.retry = missing;
        ls.retry_due = now + join_retry;
        return ls.joined;
    }

    void check(LinkState* ls, ubyte family)
    {
        ls.checking = family;
        ls.checks = 0;
        ls.check_due = jitter(now, 0, 250);
        for (MDNSAdvert* p = adverts; p; p = p.next)
            if (p.link is ls)
                p.probes_sent = 0;
        ask_again(ls);
    }

    void ask_again(LinkState* ls)
    {
        for (MDNSRequest* r = requests; r; r = r.next)
            if (r.question.link is ls)
                r.question.reset(now);
    }

    void leave(LinkState* ls)
    {
        if (ls.joined6)
            transport.leave(ls.object, IPAddr.any);
        if (ls.joined4)
            transport.leave(ls.object, ls.address4);
        ls.joined6 = ls.joined4 = false;
        ls.checking = 0;
    }

    void suspend_link(LinkState* ls)
    {
        ls.retry = false;
        if (!ls.joined)
            return;
        ls.deferred = false;
        for (Item* it = ls.items; it; it = it.next)
        {
            it.deferred = 0;
            it.announcements = 0;
            it.sent[] = 0;
            if (it.kind == Kind.service)
                foreach (ref when; service(it).subtype_sent[])
                    when = 0;
            if (it.state == ItemState.live)
            {
                it.answer = all_units(it);
                it.state = ItemState.restarting;
            }
            if (!it.pub || !probing(it))
                continue;
            MDNSAdvert* p = it.pub;
            if (p.phase == Phase.reported && p.outcome != MDNSEvent.established)
                continue;
            p.phase = Phase.waiting;
            if (it.kind == Kind.service && service(it).host is &ls.device)
                p.device = true;
        }
        goodbye(ls);
        ls.looped.clear();
        ls.missed = false;
        if (hearing is ls)
            hearing = null;
        if (ls.device.item.state != ItemState.withdrawn)
            ls.device.item.state = ItemState.pending;
        leave(ls);
    }

    void link_signal(ActiveObject link, StateSignal signal)
    {
        LinkState* ls = links;
        while (ls && ls.object !is link)
            ls = ls.next;
        if (!ls)
            return;
        if (signal == StateSignal.destroyed)
            ls.object = null;
        sync_time();
        if (!transport)
            return rearm();
        if (!ls.object || signal == StateSignal.offline || signal == StateSignal.link_down)
            suspend_link(ls);
        if (!ls.object || (!ls.joined && (signal == StateSignal.online || signal == StateSignal.link_up)))
            configure(ls);
        rearm();
    }

    void receive(const(ubyte)[] data, ref const InetAddress source, ref const InetAddress destination, BaseInterface ingress, MonoTime time)
    {
        LinkState* ls = links;
        while (ls && (!ingress || ls.object !is ingress))
            ls = ls.next;
        bool v4 = destination.family == AddressFamily.ipv4;
        if (!ls || !(v4 ? ls.joined4 : ls.joined6))
            return;
        set_time(time);
        bool multicast = v4 ? destination._a.ipv4.addr.is_multicast : destination._a.ipv6.addr.is_multicast;
        bool to_group = v4 ? destination._a.ipv4.addr == mdns_address4 : destination._a.ipv6.addr == mdns_address;
        // RFC 6762 section 11: a packet to the group came from this link whatever its source prefix.
        if (multicast ? !to_group : !on_link(ls, source))
            return;
        DNSReader start;
        if (!start.open(data) || (start.flags & DNSFlags.OPCODE) != 0)
            return;
        DNSReader check = start;
        if (check.validate() <= 0)
            return;
        if (!(start.flags & DNSFlags.QR))
            incoming_query(ls, start, source, ls.checking == (v4 ? family4 : family6));
        else if (source.port == mdns_port && !echoed(ls, source, data, multicast))
        {
            DNSReader rd = start;
            rd.skip_questions();
            DNSReader answers = rd;
            scan(ls, rd, owns(ls, source, true) ? Match.same_host : Match.response);
            deliver(ls, answers);
        }
        rearm();
    }

    bool echoed(LinkState* ls, ref const InetAddress source, const(ubyte)[] message, bool multicast)
    {
        version (UseInternalIPStack)
            return owns(ls, source, true);
        else
        {
            // Other mDNS programs on the host send from our address too. Each multicast we send comes back once, on its own adapter.
            if (!multicast)
                return false;
            bool v4 = source.family == AddressFamily.ipv4;
            int adapter = v4 ? ls.object.kernel_ifindex : ls.object.kernel_ifindex6;
            ulong hash = fnv1a64(message);
            foreach (ref e; echoes)
            {
                if (e.hash == hash && e.v4 == v4 && e.adapter == adapter && recent(e.sent, ticks))
                {
                    e = Echo();
                    return true;
                }
            }
            return false;
        }
    }

    void addresses_changed(MonoTime time)
    {
        set_time(time);
        refresh = true;
        rearm();
    }

    void tick(MonoTime time)
    {
        set_time(time);
        scheduled = false;
        hear_ourselves();
        MDNSRequest* r = requests;
        while (r)
        {
            if (!r.question.link.object || (r.deadline && r.deadline <= ticks))
            {
                MDNSHandler handler = r.handler;
                cancel(r);
                handler(null);
                r = requests;
                continue;
            }
            r = r.next;
        }
        if (!transport)
            return rearm();
        for (r = requests; r; r = r.next)
        {
            Question* q = r.question;
            if (q.link.joined && q.interval && !before(now, q.due))
                ask(q);
        }
        for (LinkState* ls = links; ls; ls = ls.next)
        {
            if (!ls.retry || before(now, ls.retry_due))
                continue;
            bool was6 = ls.joined6, was4 = ls.joined4;
            if (!join(ls) || (was6 == ls.joined6 && was4 == ls.joined4))
                continue;
            if (was6 || was4)
                check(ls, was6 ? family4 : family6);
            else
                configure(ls);
        }
        if (refresh)
        {
            refresh = false;
            for (LinkState* ls = links; ls; ls = ls.next)
            {
                // A new IPv4 address is a new way onto the link, so names are probed again.
                if (ls.joined && link_address(ls.object) != ls.address4)
                    suspend_link(ls);
                if (!ls.joined && ls.object)
                    configure(ls);
                MDNSHost* device = &ls.device;
                if (device.item.state != ItemState.live && device.item.state != ItemState.probing)
                    continue;
                Array!ubyte current;
                link_addresses(ls, current);
                if (device.item.state == ItemState.live)
                    set_addresses(ls, device, current, device_ttl);
                else if (current[] != device.addrs[])
                {
                    move(current, device.addrs);
                    for (MDNSAdvert* p = adverts; p; p = p.next)
                        if (p.link is ls && p.device && p.phase == Phase.probing)
                            p.probes_sent = 0;
                }
            }
        }
        for (MDNSAdvert* p = adverts; p; p = p.next)
        {
            if (p.phase != Phase.probing || before(now, p.next_probe))
                continue;
            if (p.probes_sent < probe_count)
            {
                if (!send_probe(p.link, p))
                {
                    p.next_probe = now + 1000;
                    continue;
                }
                ++p.probes_sent;
                p.next_probe = now + probe_interval;
            }
            else
                report(p, MDNSEvent.established);
        }

        for (LinkState* ls = links; ls; ls = ls.next)
        {
            if (ls.deferred && !before(now, ls.deferred_due))
            {
                ls.deferred = false;
                for (Item* it = ls.items; it; it = it.next)
                {
                    if (it.state == ItemState.live)
                        it.answer = it.deferred;
                    it.deferred = 0;
                }
                multicast(ls, true);
            }
            if (ls.checking && !before(now, ls.check_due))
            {
                if (ls.checks < probe_count)
                {
                    bool sent = send_probe(ls, null);
                    ls.checks += sent;
                    ls.check_due = now + (sent ? probe_interval : 1000);
                }
                else
                {
                    ls.checking = 0;
                    for (Item* it = ls.items; it; it = it.next)
                        announce(it);
                }
            }
            bool due;
            for (Item* it = ls.items; it; it = it.next)
            {
                if (it.state != ItemState.live || !it.announcements || before(now, it.announce_due))
                    continue;
                it.answer = all_units(it);
                --it.announcements;
                it.announce_due = now + 1000;
                due = true;
            }
            if (due)
                multicast(ls, false);
        }

        while (reports)
            reports = settle_one() || report_one();
        rearm();
    }

private:

    void sync_time()
    {
        set_time(transport ? transport.clock() : getTime());
    }

    void set_time(MonoTime time)
    {
        ticks = time.ticks;
        now = millis(time);
    }

    void rearm()
    {
        int delay = int.max;
        for (MDNSRequest* r = requests; r; r = r.next)
        {
            Question* q = r.question;
            if (!q.link.object || (r.deadline && r.deadline <= ticks))
                delay = 0;
            else if (r.deadline)
            {
                long remaining = Duration(r.deadline - ticks).as!"msecs" + 1;
                if (remaining < delay)
                    delay = cast(int)remaining;
                else if (delay == int.max)
                    --delay;
            }
            if (q.link.joined && q.interval)
                sooner(delay, now, q.due);
        }
        if (transport && (reports || refresh))
            delay = 0;
        for (MDNSAdvert* p = adverts; p; p = p.next)
            if (p.phase == Phase.probing)
                sooner(delay, now, p.next_probe);
        for (LinkState* ls = links; ls; ls = ls.next)
        {
            if (ls.looped.length)
                delay = 0;
            if (ls.retry)
                sooner(delay, now, ls.retry_due);
            if (ls.deferred)
                sooner(delay, now, ls.deferred_due);
            if (ls.checking)
                sooner(delay, now, ls.check_due);
            for (Item* it = ls.items; it; it = it.next)
                if (it.announcements)
                    sooner(delay, now, it.announce_due);
        }
        bool pending = delay != int.max;
        uint next = now + delay;
        if (scheduled == pending && (!pending || next == armed))
            return;
        scheduled = pending;
        armed = next;
        MonoTime when = pending ? MonoTime(ticks) + delay.msecs : MonoTime();
        if (transport)
            transport.wake(when);
        else if (g_app)
            MDNSModule.module_state.wake(when);
    }

    void report(MDNSAdvert* p, MDNSEvent event)
    {
        if (p.phase != Phase.probing && p.phase != Phase.waiting)
            return;
        p.phase = Phase.reported;
        p.outcome = event;
        reports = true;
    }

    bool settle_one()
    {
        MDNSAdvert* p = adverts;
        while (p && p.phase != Phase.reported)
            p = p.next;
        if (!p)
            return false;
        LinkState* ls = p.link;
        MDNSEvent event = p.outcome;
        if (event == MDNSEvent.established && !ready(p))
            event = MDNSEvent.failed;
        bool success = event == MDNSEvent.established;
        bool added;
        for (Item* it = ls.items; it; it = it.next)
        {
            if (it.pub !is p || !probing(it))
                continue;
            if (success)
            {
                it.state = ItemState.live;
                announce(it);
            }
            else if (it.state == ItemState.probing)
            {
                it.state = ItemState.discarded;
                added = true;
            }
        }
        if (p.device && success && ls.device.item.state == ItemState.probing)
        {
            ls.device.item.state = ItemState.live;
            announce(&ls.device.item);
        }
        p.phase = Phase.idle;
        release_device(p);
        if (!success && !added)
        {
            for (Item* it = ls.items; it; it = it.next)
            {
                if (it.pub is p && it.state == ItemState.restarting)
                {
                    it.state = ItemState.withdrawn;
                    it.report = event;
                }
            }
            return true;
        }
        if (added)
            resume_prior(p);
        p.on_event(p, event, null, null);
        if (added)
            for (LinkState* link = links; link; link = link.next)
                free_items(link, null, null, Free.discarded);
        return true;
    }

    bool report_one()
    {
        for (LinkState* ls = links; ls; ls = ls.next)
        {
            for (Item* it = ls.items; it; it = it.next)
            {
                if (it.report == MDNSEvent.established)
                    continue;
                MDNSEvent event = it.report;
                it.report = MDNSEvent.established;
                bool is_host = it.kind == Kind.host;
                it.pub.on_event(it.pub, event, is_host ? host(it) : null, is_host ? null : service(it));
                return true;
            }
        }
        return false;
    }

    void release_device(MDNSAdvert* p)
    {
        if (!p.device)
            return;
        p.device = false;
        LinkState* ls = p.link;
        for (MDNSAdvert* other = adverts; other; other = other.next)
            if (other.link is ls && other.device)
                return;
        if (ls.device.item.state == ItemState.probing)
            ls.device.item.state = ItemState.pending;
    }

    bool ready(MDNSAdvert* p)
    {
        LinkState* ls = p.link;
        if (!ls.object)
            return false;
        for (Item* it = ls.items; it; it = it.next)
        {
            if (it.pub !is p || it.kind != Kind.service || !probing(it))
                continue;
            MDNSHost* h = service(it).host;
            if (!h || (h.item.state != ItemState.live && !subject(p, &h.item)))
                return false;
        }
        return true;
    }

    void ask(Question* q)
    {
        ubyte[max_message] buffer = void;
        DNSWriter w = DNSWriter(buffer[], 0, 0);
        w.question(q.name[], q.type, DNSClass.IN);
        KnownAnswer** slot = &q.known;
        while (*slot)
        {
            KnownAnswer* a = *slot;
            long age = Duration(ticks - a.received).as!"seconds";
            if (age * 2 >= a.ttl)
            {
                q.forget(slot);
                continue;
            }
            auto mark = w.mark();
            size_t at = w.record(q.name[], a.type, DNSClass.IN, a.ttl - cast(uint)age);
            w.bytes(a.data[]);
            w.end_record(DNSSection.answer, at);
            if (w.fail)
            {
                w.rollback(mark);
                break;
            }
            slot = &a.next;
        }
        send_group(q.link, w.message());
        loop_back(q.link, w.message());
        q.due = now + q.interval;
        if (q.interval < 1800000)
            q.interval *= 2;
        else
            q.interval = 3600000;
    }

    void deliver(LinkState* ls, ref const DNSReader answers)
    {
        // Questions take the whole packet before any handler runs, so one that joins a question gets a query without these answers.
        for (MDNSRequest* r = requests; r; r = r.next)
            if (r.question.link is ls)
                learn(r.question, answers);

        // Both the current listener and its successor can disappear inside a handler.
        for (current = requests; current; current = following)
        {
            following = current.next;
            Question* q = current.question;
            if (q.link !is ls || !q.answered)
                continue;
            DNSReader rd = answers;
            while (current && ls.object && rd.more())
            {
                DNSRecord rec;
                rd.record(rec);
                if (rec.class_ != DNSClass.IN || rec.section == DNSSection.authority)
                    continue;
                if (rec.section != DNSSection.additional && !q.matches(rd, rec))
                    continue;
                ubyte[max_name] name = void;
                ubyte[max_rdata] buffer = void;
                MDNSResult result = MDNSResult(ls.object, name[0 .. name_at(rd.message, rec.name, name[])], record_data(rd.message, rec, buffer), rec.ttl, rec.type, rec.section);
                current.handler(&result);
            }
        }
    }

    void learn(Question* q, ref const DNSReader answers)
    {
        q.answered = false;
        bool denied;
        DNSReader rd = answers;
        while (rd.more())
        {
            DNSRecord rec;
            rd.record(rec);
            if (rec.class_ != DNSClass.IN || rec.section == DNSSection.authority)
                continue;
            if (rec.type == DNSType.NSEC && rec.flush && rec.ttl && !q.answered && name_equal(rd.message, rec.name, q.name[]))
                denied = nsec_denies(rd.message, rec, q.type);
            if (!q.matches(rd, rec))
                continue;
            q.answered = true;
            denied = false;
            ubyte[max_rdata] buffer = void;
            // A flushed record completes its own type, but ANY may have others to come.
            if (rec.flush && rec.ttl && q.type != DNSType.ANY)
                q.interval = 0;
            else if (q.interval && rec.section == DNSSection.answer)
                q.remember(rec.type, record_data(rd.message, rec, buffer), rec.ttl, ticks);
        }
        if (!denied)
            return;
        for (MDNSRequest* r = requests; r; r = r.next)
            if (r.question is q && r.deadline)
                r.deadline = ticks;
    }

    bool send_group(LinkState* ls, const(ubyte)[] message, uint families = family6 | family4)
    {
        InetAddress group = InetAddress(mdns_address, mdns_port, 0, ls.zone);
        bool sent = (families & family6) && ls.joined6 && send(ls.object, group, message);
        if ((families & family4) && ls.joined4)
        {
            group = InetAddress(mdns_address4, mdns_port);
            sent |= send(ls.object, group, message);
        }
        return sent;
    }

    // Probes for the names `p` is adding, or without one, for the live names on the family being checked.
    bool send_probe(LinkState* ls, MDNSAdvert* p)
    {
        if (!ls.object)
            return false;
        size_t total;
        for (Item* it = ls.items; it; it = it.next)
            total += probes(p, it);
        ubyte[max_message] buffer = void;
        size_t first = 0;
        while (first < total)
        {
            size_t count = 1;
            while (first + count < total && probe_message(ls, p, first, count + 1, buffer[]))
                ++count;
            size_t length = probe_message(ls, p, first, count, buffer[]);
            if (!length || !send_group(ls, buffer[0 .. length], p ? family6 | family4 : ls.checking))
                return false;
            first += count;
        }
        return true;
    }

    size_t probe_message(LinkState* ls, MDNSAdvert* p, size_t first, size_t count, ubyte[] buffer)
    {
        DNSWriter w = DNSWriter(buffer, 0, 0);
        foreach (pass; 0 .. 2)
        {
            size_t i;
            for (Item* it = ls.items; it; it = it.next)
            {
                if (!probes(p, it))
                    continue;
                if (i >= first && i < first + count)
                {
                    if (!pass)
                        w.question(it.name[], DNSType.ANY, probe_class);
                    else
                        foreach (k; 0 .. units(it))
                            if (unique(it, k))
                                put_unit(w, it, k, DNSSection.authority, Send.probe);
                }
                ++i;
            }
        }
        return w.message().length;
    }

    void incoming_query(LinkState* ls, ref const DNSReader start, ref const InetAddress source, bool checking = false)
    {
        bool probe = start.count[DNSSection.authority] != 0;
        if (probe)
        {
            for (MDNSAdvert* p = adverts; p; p = p.next)
            {
                if (p.link is ls && p.phase == Phase.probing && loses_tiebreak(ls, p, start))
                {
                    p.probes_sent = 0;
                    p.next_probe = now + 1000;
                }
            }
            if (checking && loses_tiebreak(ls, null, start))
            {
                ls.checks = 0;
                ls.check_due = now + 1000;
            }
        }
        if (checking)
            return;

        DNSReader rd;
        rd.open(start.message);
        bool unicast = on_link(ls, source);
        bool any;
        foreach (i; 0 .. rd.count[DNSSection.question])
        {
            DNSQuestion q;
            rd.question(q);
            if (q.class_ != DNSClass.IN && q.class_ != DNSClass.ANY)
                continue;
            ubyte[max_name] name = void;
            if (match(ls, name[0 .. name_at(rd.message, q.name, name[])], q.type, null, 0, Match.question))
            {
                any = true;
                unicast &= q.unicast;
            }
        }
        if (!any)
            return;
        scan(ls, rd, Match.known);

        bool marked, delay;
        for (Item* it = ls.items; it; it = it.next)
        {
            // A partial address set would flush the known addresses from the querier's cache.
            if (it.kind == Kind.host && (it.answer & ~nsec_unit))
                it.answer |= all_units(it);
            if (it.answer)
                marked = true;
            if (it.kind == Kind.service && (it.answer & shared_units))
                delay = true;
        }
        bool legacy = source.port != mdns_port;
        if (legacy || unicast)
        {
            add_additionals(ls);
            transmit(ls, legacy ? Send.legacy : Send.unicast, &source, legacy ? start.message : null);
            return;
        }
        if (marked && !delay)
        {
            multicast(ls, true, probe);
            return;
        }
        for (Item* it = ls.items; it; it = it.next)
        {
            it.deferred |= it.answer;
            it.answer = 0;
        }
        if (marked && !ls.deferred)
        {
            ls.deferred_due = jitter(now, 20, 101);
            ls.deferred = true;
        }
    }

    void scan(LinkState* ls, ref DNSReader rd, Match action)
    {
        uint sections = action == Match.known ? 1 << DNSSection.answer : 1 << DNSSection.answer | 1 << DNSSection.additional;
        uint min_ttl = action != Match.known;
        while (rd.more())
        {
            DNSRecord rec;
            rd.record(rec);
            if (rec.class_ != DNSClass.IN || !(sections & (1 << rec.section)) || rec.ttl < min_ttl || (rec.type == DNSType.NSEC && action != Match.known))
                continue;
            ubyte[max_name] name = void;
            ubyte[max_rdata] buffer = void;
            match(ls, name[0 .. name_at(rd.message, rec.name, name[])], rec.type, record_data(rd.message, rec, buffer), rec.ttl, action);
        }
    }

    bool match(LinkState* ls, const(ubyte)[] owner, DNSType type, const(ubyte)[] data, uint ttl, Match action)
    {
        bool any;
        ubyte[max_name] buffer = void;
        for (Item* it = ls.items; it; it = it.next)
        {
            bool checking = probing(it);
            if (it.state != ItemState.live && !(checking && action >= Match.response))
                continue;
            // The system's own responder normally shares this device's name, and may list more of its addresses.
            if (action == Match.same_host && it is &ls.device.item)
                continue;
            bool named, typed, same, held;
            foreach (k; 0 .. units(it))
            {
                Unit u = unit(it, k, buffer);
                if (!wire_equal(owner, u.owner))
                    continue;
                bool equal = u.type == type && u.data == data;
                if (action == Match.question)
                {
                    if (u.type == type || type == DNSType.ANY)
                    {
                        it.answer |= 1u << k;
                        held = any = true;
                    }
                }
                else if (action == Match.known)
                {
                    if (equal && ulong(ttl) * 2 >= it.ttl)
                        it.answer &= ~(1u << k);
                }
                else if (unique(it, k))
                {
                    named = true;
                    typed |= u.type == type;
                    same |= equal;
                }
            }
            if (action == Match.question)
            {
                if (!held && missing_types(ls, it) && wire_equal(owner, it.name[]))
                {
                    it.answer |= nsec_unit;
                    any = true;
                }
            }
            else if (type == DNSType.NSEC && it.kind == Kind.host && wire_equal(owner, it.name[]) && ulong(ttl) * 2 >= it.ttl)
            {
                ubyte[6] map = void;
                const(ubyte)[] types = type_map(it, map);
                if (data.length > types.length && data[$ - types.length .. $] == types)
                    it.answer &= ~nsec_unit;
            }
            if (!named || same || !(checking || typed))
                continue;
            if (!checking)
                withdraw(ls, it);
            else
                for (MDNSAdvert* p = adverts; p; p = p.next)
                    if (p.link is ls && subject(p, it))
                        report(p, MDNSEvent.conflict);
        }
        return any;
    }

    void withdraw(LinkState* ls, Item* it)
    {
        retire(it);
        if (it.pub)
            it.report = MDNSEvent.conflict;
        if (it is &ls.device.item)
        {
            for (Item* t = ls.items; t; t = t.next)
            {
                if (t.kind == Kind.service && service(t).host is &ls.device && t.state == ItemState.live)
                {
                    retire(t);
                    t.report = MDNSEvent.conflict;
                }
            }
        }
        reports = true;
        goodbye(ls);
    }

    bool loses_tiebreak(LinkState* ls, MDNSAdvert* p, ref const DNSReader start)
    {
        for (Item* it = ls.items; it; it = it.next)
        {
            if (!probes(p, it))
                continue;
            DNSReader rd;
            rd.open(start.message);
            if (asks(rd, it.name[]) && peer_wins(rd.message, it))
                return true;
        }
        return false;
    }

    void add_additionals(LinkState* ls)
    {
        for (Item* it = ls.items; it; it = it.next)
        {
            if (it.kind == Kind.host)
            {
                if (it.answer)
                    it.additional = all_units(it) | missing_types(ls, it);
                continue;
            }
            uint answer = it.answer;
            if (answer & ~(services_ptr | srv_unit | txt_unit))
                it.additional |= srv_unit | txt_unit;
            MDNSHost* h = service(it).host;
            if ((answer & ~(services_ptr | txt_unit)) && h && h.item.state == ItemState.live)
                h.item.additional = all_units(&h.item) | missing_types(ls, &h.item);
        }
    }

    void drop_recent(LinkState* ls)
    {
        for (Item* it = ls.items; it; it = it.next)
        {
            uint blocked;
            if (it.kind == Kind.host)
                blocked = (recent(it.sent[0], ticks) ? ~nsec_unit : 0) | (recent(it.sent[nsec_index], ticks) ? nsec_unit : 0);
            else
            {
                foreach (j; 0 .. it.sent.length)
                    if (recent(it.sent[j], ticks))
                        blocked |= 1u << j;
                foreach (j, when; service(it).subtype_sent[])
                    if (recent(when, ticks))
                        blocked |= 1u << (UnitIndex.subtype + j);
            }
            it.answer &= ~blocked;
            it.additional &= ~blocked;
        }
    }

    void multicast(LinkState* ls, bool with_additionals, bool probe = false)
    {
        if (with_additionals)
        {
            add_additionals(ls);
            if (!probe)
                drop_recent(ls);
        }
        transmit(ls, Send.multicast);
    }

    void goodbye(LinkState* ls)
    {
        transmit(ls, Send.goodbye);
    }

    void transmit(LinkState* ls, Send mode, const(InetAddress)* to = null, const(ubyte)[] query = null)
    {
        services_once(ls, mode == Send.goodbye);
        if (ls.joined && ls.object)
        {
            ubyte[max_message] buffer = void;
            DNSWriter w = DNSWriter(buffer[], 0, DNSFlags.QR | DNSFlags.AA);
            DNSReader rd;
            if (rd.open(query))
            {
                buffer[0 .. 2] = nativeToBigEndian(rd.id);
                foreach (i; 0 .. rd.count[DNSSection.question])
                {
                    DNSQuestion q;
                    rd.question(q);
                    ubyte[max_name] name = void;
                    w.question(name[0 .. name_at(rd.message, q.name, name[])], q.type, q.class_);
                }
            }
            DNSWriter.Mark base = w.mark();
            bool denied; // one-shot askers don't know NSEC; a reply without answers tells them
            foreach (pass; 0 .. 2)
            {
                if (w.fail || (pass && !w.count[DNSSection.answer]))
                    break;
                DNSSection section = pass ? DNSSection.additional : DNSSection.answer;
                for (Item* it = ls.items; it; it = it.next)
                {
                    uint bits = pass ? it.additional & ~it.answer : it.answer;
                    if (it.kind == Kind.host && mode > Send.unicast)
                    {
                        denied |= mode == Send.legacy && !pass && (bits & nsec_unit);
                        bits &= ~nsec_unit;
                    }
                    uint k;
                    while (bits)
                    {
                        while (!(bits & (1u << k)))
                            ++k;
                        uint mask = it.kind == Kind.host && k < 31 ? bits & ~nsec_unit : 1u << k;
                        DNSWriter.Mark mark = w.mark();
                        ushort count = w.count[section];
                        if (it.kind == Kind.host && k == 31)
                            put_nsec(w, it, section);
                        else if (it.kind == Kind.host)
                        {
                            foreach (j; 0 .. units(it))
                                put_unit(w, it, j, section, mode);
                        }
                        else
                            put_unit(w, it, k, section, mode);
                        if (!w.fail)
                        {
                            if (mode == Send.multicast)
                                it.written |= mask;
                            bits &= ~mask;
                            continue;
                        }
                        w.rollback(mark);
                        w.count[section] = count;
                        if (pass || !w.count[DNSSection.answer])
                        {
                            bits &= ~mask;
                            continue;
                        }
                        send_packet(ls, to, w, mode);
                        w.rollback(base);
                        w.count[DNSSection.answer] = 0;
                    }
                }
            }
            if (w.count[DNSSection.answer] || denied)
                send_packet(ls, to, w, mode);
        }
        for (Item* it = ls.items; it; it = it.next)
        {
            it.answer = 0;
            it.additional = 0;
        }
    }

    bool send(BaseInterface link, ref const InetAddress dst, const(ubyte)[] message)
    {
        if (!transport.send(link, dst, message))
            return false;
        version (UseInternalIPStack) {} else
        {
            bool v4 = dst.family == AddressFamily.ipv4;
            if ((message[2] & 0x80) && (v4 ? dst._a.ipv4.addr.is_multicast : dst._a.ipv6.addr.is_multicast))
                echoes[next_echo++ % $] = Echo(fnv1a64(message), ticks, v4 ? link.kernel_ifindex : link.kernel_ifindex6, v4);
        }
        return true;
    }

    // Lookups on this device also find what it advertises, though multicast from our own IP stack never comes back.
    // A goodbye is always kept: asking again can't bring it back, and it is smaller than the adverts it lets go of.
    void loop_back(LinkState* ls, const(ubyte)[] message, bool goodbye = false)
    {
        for (MDNSRequest* r = requests; r; r = r.next)
        {
            if (r.question.link !is ls)
                continue;
            if (!goodbye && ls.looped.length + 2 + message.length > max_looped)
            {
                ls.missed = true;
                return;
            }
            ls.looped ~= nativeToBigEndian(cast(ushort)message.length)[];
            ls.looped ~= message;
            return;
        }
    }

    void hear_ourselves()
    {
        LinkState* ls = links;
        while (ls && !ls.looped.length)
            ls = ls.next;
        if (!ls)
            return;
        Array!ubyte packets = ls.looped.move;
        if (ls.missed)
        {
            // Asking again brings what was dropped, less what has been heard by then.
            ls.missed = false;
            for (MDNSRequest* r = requests; r; r = r.next)
            {
                if (r.question.link !is ls)
                    continue;
                r.question.interval = 1000;
                r.question.due = jitter(now, 1020, 101);
            }
        }
        hearing = ls; // a handler can release or suspend it
        for (size_t at = 0; hearing && at < packets.length;)
        {
            size_t end = at + 2 + packets[][at .. at + 2][0 .. 2].bigEndianToNative!ushort;
            DNSReader rd;
            rd.open(packets[][at + 2 .. end]);
            at = end;
            if (!(rd.flags & DNSFlags.QR))
                incoming_query(ls, rd, InetAddress(mdns_address, mdns_port, 0, ls.zone));
            else if (rd.skip_questions())
                deliver(ls, rd);
        }
        hearing = null;
    }

    void send_packet(LinkState* ls, const(InetAddress)* to, ref DNSWriter w, Send mode)
    {
        bool sent = to ? send(ls.object, *to, w.message()) : send_group(ls, w.message(), (family6 | family4) & ~ls.checking);
        if (!to)
            loop_back(ls, w.message(), mode == Send.goodbye);
        if (mode != Send.multicast)
            return;
        for (Item* it = ls.items; it; it = it.next)
        {
            uint bits = it.written;
            it.written = 0;
            if (!sent || !bits)
                continue;
            if (it.kind == Kind.host)
            {
                if (bits & ~nsec_unit)
                    it.sent[0] = ticks;
                if (bits & nsec_unit)
                    it.sent[nsec_index] = ticks;
                continue;
            }
            foreach (j; 0 .. it.sent.length)
                if (bits & (1u << j))
                    it.sent[j] = ticks;
            if (bits & services_ptr)
            {
                for (Item* t = ls.items; t; t = t.next)
                    if (same_type(t, service(it)))
                        t.sent[UnitIndex.services] = ticks;
            }
            foreach (j, ref when; service(it).subtype_sent[])
                if (bits & (1u << (UnitIndex.subtype + j)))
                    when = ticks;
        }
    }

    void set_addresses(LinkState* ls, MDNSHost* h, ref Array!ubyte addrs, uint ttl)
    {
        if (addrs[] == h.addrs[] && ttl == h.item.ttl)
            return;
        // RFC 6762 section 8.4: the flushing announcement replaces the old addresses, so only an empty set says goodbye.
        if (!addrs.length && h.item.state == ItemState.live)
        {
            h.item.answer = all_units(&h.item);
            goodbye(ls);
        }
        move(addrs, h.addrs);
        h.item.ttl = ttl;
        announce(&h.item);
    }

    void announce(Item* it)
    {
        if (it.state != ItemState.live)
            return;
        it.announcements = announce_count;
        it.announce_due = now;
        it.deferred = 0;
    }

    void free_items(LinkState* ls, MDNSAdvert* p, Item* only, Free which)
    {
        for (Item** ip = &ls.items; *ip; )
        {
            Item* it = *ip;
            if (only ? it !is only : (p && it.pub !is p) || !doomed(it.state, which))
            {
                ip = &it.next;
                continue;
            }
            *ip = it.next;
            if (it.kind == Kind.host)
            {
                for (Item* t = ls.items; t; t = t.next)
                    if (t.kind == Kind.service && service(t).host is host(it))
                        service(t).host = null;
                free(host(it));
                continue;
            }
            bool device = service(it).host is &ls.device;
            free(service(it));
            if (device && --ls.device_users == 0)
            {
                retire(&ls.device.item);
                goodbye(ls);
                ls.device.item.state = ItemState.pending;
            }
        }
    }
}


MDNSHost* host(Item* it) pure
    => cast(MDNSHost*)it;

MDNSService* service(Item* it) pure
    => cast(MDNSService*)it;

void append(MDNSAdvert* p, Item* it, Kind kind, Duration ttl)
{
    it.pub = p;
    it.kind = kind;
    it.ttl = ttl_seconds(ttl);
    Item** tail = &p.link.items;
    while (*tail)
        tail = &(*tail).next;
    *tail = it;
}

uint ttl_seconds(Duration ttl)
    => cast(uint)ttl.as!"seconds";

bool updatable(Item* it)
    => it.state == ItemState.live || it.state == ItemState.restarting;

bool probing(Item* it)
    => it.state == ItemState.probing || it.state == ItemState.restarting;

bool subject(MDNSAdvert* p, Item* it)
    => probing(it) && (it.pub is p || (it is &p.link.device.item && p.device));

bool probes(MDNSAdvert* p, Item* it)
    => p ? subject(p, it) : it.state == ItemState.live;

bool taken(LinkState* ls, Item* self)
{
    for (Item* it = ls.items; it; it = it.next)
        if (it !is self && (it is &ls.device.item || probing(it) || it.state == ItemState.live) && wire_equal(it.name[], self.name[]))
            return true;
    return false;
}

bool probe_fits(MDNSService* s, size_t txt)
    => 40 + s.item.name.length + s.srv.length + txt <= max_message;

uint units(Item* it)
    => it.kind == Kind.service ? UnitIndex.subtype + cast(uint)service(it).subtype_sent.length : cast(uint)host(it).addrs.length / 16;

uint all_units(Item* it)
{
    uint n = units(it);
    return n ? uint.max >> (32 - n) : 0;
}

bool unique(Item* it, uint k)
    => it.kind == Kind.host || k == UnitIndex.srv || k == UnitIndex.txt;

Unit unit(Item* it, uint k, ref ubyte[max_name] buffer)
{
    Unit u;
    u.owner = it.name[];
    if (it.kind == Kind.host)
    {
        u.data = host(it).addrs[][16 * k .. 16 * (k + 1)];
        u.type = DNSType.AAAA;
        if (u.data[0 .. 12] == mapped_prefix[])
        {
            u.data = u.data[12 .. 16];
            u.type = DNSType.A;
        }
        return u;
    }
    MDNSService* s = service(it);
    const(ubyte)[] type = service_type(s);
    u.type = k == UnitIndex.srv ? DNSType.SRV : k == UnitIndex.txt ? DNSType.TXT : DNSType.PTR;
    u.data = it.name[];
    if (k == UnitIndex.instance)
        u.owner = type;
    else if (k == UnitIndex.services)
    {
        u.owner = services_name;
        u.data = type;
    }
    else if (k == UnitIndex.srv)
        u.data = s.srv[];
    else if (k == UnitIndex.txt)
        u.data = s.txt[];
    else
    {
        ByteWriter w = ByteWriter(buffer[]);
        w.bytes(label_at(s.subtypes[], k - UnitIndex.subtype));
        w.bytes(subtype_infix);
        w.bytes(type);
        u.owner = w.data;
    }
    return u;
}

void put_unit(ref DNSWriter w, Item* it, uint k, DNSSection section, Send mode)
{
    ubyte[max_name] buffer = void;
    Unit u = unit(it, k, buffer);
    uint ttl = mode == Send.goodbye ? 0 : mode == Send.legacy && it.ttl > 10 ? 10 : it.ttl;
    // A goodbye never flushes: it would age out the rest of its set on every peer.
    bool flush = u.type != DNSType.PTR && mode <= Send.unicast;
    size_t at = w.record(u.owner, u.type, cast(ushort)(DNSClass.IN | (flush ? 0x8000 : 0)), ttl);
    if (u.type == DNSType.PTR)
        w.put_name(u.data);
    else if (u.type == DNSType.SRV)
    {
        w.bytes(u.data[0 .. 6]);
        // RFC 6762 section 18.14: only multicast DNS compresses an SRV target.
        w.put_name(u.data[6 .. $], mode != Send.legacy);
    }
    else
        w.bytes(u.data);
    w.end_record(section, at);
}

// Only for a name whose records are all ours. The host system may publish more addresses for this device's name.
uint missing_types(LinkState* ls, Item* it)
{
    version (UseInternalIPStack) {} else
        if (it is &ls.device.item)
            return 0;
    return it.kind == Kind.host && all_units(it) ? nsec_unit : 0;
}

const(ubyte)[] type_map(Item* it, return ref ubyte[6] map)
{
    map = 0;
    ubyte[max_name] buffer = void;
    foreach (k; 0 .. units(it))
    {
        uint type = unit(it, k, buffer).type;
        map[2 + type / 8] |= 0x80 >> type % 8;
        if (map[1] <= type / 8)
            map[1] = cast(ubyte)(1 + type / 8);
    }
    return map[0 .. 2 + map[1]];
}

void put_nsec(ref DNSWriter w, Item* it, DNSSection section)
{
    ubyte[6] map = void;
    size_t at = w.record(it.name[], DNSType.NSEC, DNSClass.IN | 0x8000, it.ttl);
    w.put_name(it.name[]);
    w.bytes(type_map(it, map));
    w.end_record(section, at);
}

bool peer_wins(const(ubyte)[] message, Item* it)
{
    uint ours = it.kind == Kind.host ? all_units(it) : srv_unit | txt_unit;
    uint matched, below_last;
    uint below_first_extra = ours;
    bool extra;
    DNSReader rd;
    rd.open(message);
    rd.skip_questions();
    while (rd.more())
    {
        DNSRecord rec;
        rd.record(rec);
        if (rec.section != DNSSection.authority || rec.class_ != DNSClass.IN || !name_equal(rd.message, rec.name, it.name[]))
            continue;
        ubyte[max_rdata] buffer = void;
        const(ubyte)[] data = record_data(rd.message, rec, buffer);
        uint equal, below;
        for (uint k = 0; k < 32 && (ours >> k); ++k)
        {
            uint bit = 1u << k;
            if (!(ours & bit))
                continue;
            ubyte[max_name] name = void;
            Unit u = unit(it, k, name);
            int c = compare(rec.type, data, u);
            if (c == 0)
                equal |= bit;
            if (c > 0)
                below |= bit;
        }
        below_last |= below;
        matched |= equal;
        if (!equal)
        {
            extra = true;
            below_first_extra &= below;
        }
    }
    // RFC 6762 section 8.2: a smaller unmatched record loses, unless the other list ran out first.
    if (matched != ours)
        return (below_first_extra & ~matched & below_last) != 0;
    return extra && below_first_extra == ours;
}

int compare(DNSType type, const(ubyte)[] data, ref const Unit u)
{
    if (type != u.type)
        return type < u.type ? -1 : 1;
    const(ubyte)[] other = u.data;
    size_t n = data.length < other.length ? data.length : other.length;
    foreach (j; 0 .. n)
        if (data[j] != other[j])
            return data[j] < other[j] ? -1 : 1;
    return data.length < other.length ? -1 : data.length > other.length;
}

void set_port(MDNSService* s, ushort port)
{
    s.srv[][4 .. 6] = nativeToBigEndian(port);
}

const(ubyte)[] service_type(MDNSService* s)
    => s.item.name[1 + s.item.name[0] .. $];

bool same_type(Item* it, MDNSService* s)
    => it.kind == Kind.service && wire_equal(service_type(service(it)), service_type(s));

void services_once(LinkState* ls, bool goodbye)
{
    for (Item* it = ls.items; it; it = it.next)
    {
        if (it.kind != Kind.service || !(it.answer & services_ptr))
            continue;
        bool before = true;
        for (Item* t = ls.items; t; t = t.next)
        {
            if (t is it)
            {
                before = false;
                continue;
            }
            if (t.kind != Kind.service)
                continue;
            bool live = t.state == ItemState.live;
            bool answering = (t.answer & services_ptr) != 0;
            if (((goodbye && live) || (before && answering)) && same_type(t, service(it)))
            {
                it.answer &= ~services_ptr;
                break;
            }
        }
    }
}

pragma(inline, false)
bool asks(ref DNSReader rd, const(ubyte)[] name)
{
    bool asked;
    foreach (i; 0 .. rd.count[DNSSection.question])
    {
        DNSQuestion q;
        rd.question(q);
        if ((q.class_ == DNSClass.IN || q.class_ == DNSClass.ANY) && name_equal(rd.message, q.name, name))
            asked = true;
    }
    return asked;
}

pragma(inline, false)
uint jitter(uint now, uint base, uint span)
    => now + base + rand() % span;

const(ubyte)[] label_at(const(ubyte)[] labels, size_t i)
{
    size_t at = 0;
    for (; i; --i)
        at += 1 + labels[at];
    return labels[at .. at + 1 + labels[at]];
}

size_t find_label(const(ubyte)[] labels, const(ubyte)[] label)
{
    size_t i;
    for (size_t at = 0; at < labels.length; at += 1 + labels[at], ++i)
        if (wire_equal(labels[at .. at + 1 + labels[at]], label))
            return i;
    return size_t.max;
}

bool local_name(ref Array!ubyte name, const(char)[] label, const(char)[] type)
{
    ubyte[max_name] buffer = void;
    ByteWriter w = ByteWriter(buffer[]);
    if (!put_label(w, label) || (type.length && !put_labels(w, type)) || !put_labels(w, "local"))
        return false;
    w.put(0);
    if (w.fail)
        return false;
    name ~= w.data;
    return true;
}

bool subtype_labels(MDNSService* s, const(const(char)[])[] subtypes, ref Array!ubyte labels)
{
    if (subtypes.length > max_subtypes)
        return false;
    size_t fixed = subtype_infix.length + service_type(s).length;
    foreach (sub; subtypes)
    {
        ubyte[64] buffer = void;
        ByteWriter w = ByteWriter(buffer[]);
        if (!put_label(w, sub) || w.length + fixed > max_name)
            return false;
        labels ~= w.data;
    }
    return true;
}

void retire(Item* it)
{
    if (it.state == ItemState.live)
    {
        it.answer = all_units(it);
        it.state = ItemState.withdrawn;
    }
    it.deferred = 0;
    it.announcements = 0;
}

bool doomed(ItemState state, Free which) pure
    => which == Free.all || (which == Free.unpublished ? state < ItemState.live : state == ItemState.discarded);

uint millis(MonoTime time)
    => cast(uint)Duration(time.ticks).as!"msecs";

bool before(uint a, uint b)
    => cast(int)(a - b) < 0;

void sooner(ref int delay, uint now, uint when)
{
    int d = cast(int)(when - now);
    if (d < delay)
        delay = d;
}

pragma(inline, false)
bool recent(ulong at, ulong now)
    => at && now - at < rate_limit.ticks;

bool on_link(LinkState* ls, ref const InetAddress source)
    => (source.family == AddressFamily.ipv4 ? source._a.ipv4.addr.is_link_local : source._a.ipv6.addr.is_link_local) || owns(ls, source, false);

bool owns(LinkState* ls, ref const InetAddress source, bool exact)
{
    if (source.family == AddressFamily.ipv4)
        return owns!IPAddress(ls.object, source._a.ipv4.addr, exact);
    return owns!IPv6Address(ls.object, source._a.ipv6.addr, exact);
}

bool owns(Address, Addr)(BaseInterface link, ref const Addr addr, bool exact)
{
    foreach (a; Collection!Address().values)
        if (link && a.iface is link && (exact ? a.address.addr == addr : a.address.contains(addr)))
            return true;
    return false;
}

IPAddr link_address(BaseInterface link)
{
    foreach (a; Collection!IPAddress().values)
        if (link && a.iface is link && a.address.addr)
            return a.address.addr;
    return IPAddr.any;
}

void link_addresses(LinkState* ls, ref Array!ubyte addrs)
{
    BaseInterface link = ls.object;
    foreach (a; Collection!IPAddress().values)
        if (link && a.iface is link && a.address.addr && addrs.length < 16 * max_own_addresses)
            append_address(addrs, a.address.addr);
    foreach (a; Collection!IPv6Address().values)
        if (link && a.iface is link && !a.deprecated_ && addrs.length < 16 * max_own_addresses)
            addrs ~= address_bytes(a.address.addr)[];
}

bool append_addresses(ref Array!ubyte bytes, const(InetAddress)[] addrs)
{
    bytes.reserve(16 * addrs.length);
    foreach (ref a; addrs)
    {
        if (a.port)
            return false;
        if (a.family == AddressFamily.ipv4)
            append_address(bytes, a._a.ipv4.addr);
        else if (a.family == AddressFamily.ipv6)
            bytes ~= address_bytes(a._a.ipv6.addr)[];
        else
            return false;
    }
    return true;
}

void append_address(ref Array!ubyte bytes, IPAddr a)
{
    bytes ~= mapped_prefix[];
    bytes ~= a.b[];
}

ubyte[16] address_bytes(ref const IPv6Addr a) pure
{
    ubyte[16] b;
    foreach (i, w; a.s)
        b[i * 2 .. i * 2 + 2] = nativeToBigEndian(w);
    return b;
}


unittest
{
    import urt.string : StringLit;
    import manager.base : CID, ObjectFlags;
    import manager.collection : collection_type_info;
    import router.iface.packet : QueuePolicy, packet_free;

    static class Link : BaseInterface
    {
        enum type_name = "mdns-test-link";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Link, id, flags);
            _state = State.running;
        }
        override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)* policy) { packet_free(packet); return 0; }
    }

    struct Sent
    {
        BaseInterface link;
        InetAddress dst;
        Array!ubyte message;
    }

    struct Seen
    {
        MDNSAdvert* pub;
        MDNSEvent event;
        MDNSHost* host;
        MDNSService* service;
    }

    static const(ubyte)[] wire(const(char)[] text, ref ubyte[max_name] buffer)
    {
        ByteWriter w = ByteWriter(buffer[]);
        char[63] label = void;
        size_t n;
        for (size_t i = 0; i <= text.length; ++i)
        {
            if (i == text.length || text[i] == '.')
            {
                put_label(w, label[0 .. n]);
                n = 0;
                continue;
            }
            if (text[i] == '\\')
                ++i;
            label[n++] = text[i];
        }
        w.put(0);
        return w.data;
    }

    static class Harness : MDNSServer
    {
    nothrow @nogc:

        Array!Sent sent;
        Array!Seen seen;
        Array!BaseInterface joined;
        Array!BaseInterface left;
        Array!IPAddr joined4;
        Array!IPAddr left4;
        const(char)[] label;
        BaseInterface excluded;
        BaseInterface refused;
        bool refuse4;
        bool refuse6;

        bool failing;
        bool fail_next_answer;
        bool close_on_conflict;
        MonoTime armed;
        MonoTime* time;
        void delegate(MDNSAdvert*) nothrow @nogc cancel;
        void delegate(MDNSAdvert*) nothrow @nogc close;
        MDNSAdvert* cancel_on_established;
        void delegate(Item*) nothrow @nogc remove;
        Item* remove_on_established;

        ~this() {}
        this(CID id)
        {
            super(id);
        }

        void event(MDNSAdvert* pub, MDNSEvent event, MDNSHost* host, MDNSService* service)
        {
            seen ~= Seen(pub, event, host, service);
            if (event == MDNSEvent.established && remove_on_established)
            {
                remove(remove_on_established);
                remove_on_established = null;
            }
            if (event == MDNSEvent.established && cancel_on_established)
            {
                cancel(cancel_on_established);
                cancel_on_established = null;
            }
            if (event == MDNSEvent.conflict && close_on_conflict)
            {
                close_on_conflict = false;
                close(pub);
            }
        }

        size_t count(bool response, bool goodbye)
        {
            size_t n;
            foreach (ref s; sent)
            {
                DNSReader rd;
                if (!rd.open(s.message[]) || ((rd.flags & DNSFlags.QR) != 0) != response)
                    continue;
                DNSRecord first;
                rd.skip_questions();
                if (!response || !rd.count[DNSSection.answer] || (rd.record(first) && (first.ttl == 0) == goodbye))
                    ++n;
            }
            return n;
        }

        bool has(size_t index, const(char)[] name, DNSType type, DNSSection section = DNSSection.answer, uint* ttl = null, bool* flush = null, const(ubyte)[] data = null)
        {
            DNSReader rd;
            if (index >= sent.length || !rd.open(sent[index].message[]) || !rd.skip_questions())
                return false;
            ubyte[max_name] buffer;
            const(ubyte)[] wanted = wire(name, buffer);
            while (rd.more())
            {
                DNSRecord rec;
                rd.record(rec);
                if (rec.section == section && rec.type == type && name_equal(rd.message, rec.name, wanted))
                {
                    if (data.length && rd.message[rec.data .. rec.data + rec.length] != data)
                        continue;
                    if (ttl)
                        *ttl = rec.ttl;
                    if (flush)
                        *flush = rec.flush;
                    return true;
                }
            }
            return false;
        }

    protected:

        override const(char)[] device_name()
            => label.length ? label : system_hostname[];

        override bool eligible(BaseInterface link)
            => link !is excluded;

        override bool join(BaseInterface link, IPAddr local)
        {
            if (local)
            {
                joined4 ~= local;
                return link !is refused && !refuse4;
            }
            joined ~= link;
            return link !is refused && !refuse6;
        }

        override void leave(BaseInterface link, IPAddr local)
        {
            if (local)
                left4 ~= local;
            else
                left ~= link;
        }

        override bool send(BaseInterface link, ref const InetAddress dst, const(ubyte)[] message)
        {
            if (failing)
                return false;
            if (fail_next_answer && (message[2] & 0x80))
            {
                fail_next_answer = false;
                return false;
            }
            ref Sent s = sent.pushBack();
            s.link = link;
            s.dst = dst;
            s.message ~= message;
            return true;
        }

        override void wake(MonoTime when)
        {
            armed = when;
        }

        override MonoTime clock()
            => *time;
    }

    static Harness create_harness(const(char)[] name, ref MonoTime time)
    {
        Harness harness = alloc!Harness(Collection!MDNSServer().allocate_id(name));
        harness.time = &time;
        return harness;
    }

    Link link_a = Collection!Link().create("mdns-test-a");
    Link link_b = Collection!Link().create("mdns-test-b");
    scope(exit)
    {
        link_a.destroy();
        link_b.destroy();
    }

    auto saved_hostname = system_hostname;
    scope(exit) system_hostname = saved_hostname;
    system_hostname = StringLit!"OpenWatt";

    {
        import manager.console : Console, Session, StringSession;
        import manager.console.collection_commands : add_collection_commands;
        import urt.string : contains;
        import urt.variant : Variant;

        Console* console = alloc!Console(null, StringLit!"test.mdns");
        scope(exit) free(console);
        auto servers = Collection!MDNSServer();
        add_collection_commands(*console, console.create_scope(MDNSServer.path), servers._base);
        auto session = console.createSession!StringSession();
        auto remote = servers.create("peer-mdns", ObjectFlags.remote);
        auto server = servers.alloc("mdns-test", ObjectFlags.disabled);
        auto pending = servers.alloc("mdns-pending", ObjectFlags.disabled);
        assert(remote && server && pending);
        servers.add(server);
        Variant result;
        console.execute(session, "/protocol/mdns/server add name=duplicate", result);
        assert(session.getOutput().contains("Only one local mdns-server is allowed"));
        assert(servers.get("mdns-test") is server && !servers.get("duplicate"));
        system_hostname = null;
        assert(server.startup() == CompletionStatus.error && server.status_message().contains("hostname"));
        system_hostname = StringLit!"OpenWatt";
        server.destroy();
        servers.update_all();
        servers.add(pending);
        assert(servers.get("mdns-pending") is pending);
        pending.destroy();
        servers.update_all();
        auto replacement = servers.create("mdns-replacement", ObjectFlags.disabled);
        assert(replacement);
        replacement.destroy();
        remote.destroy();
        console.destroy_session(session);
        Collection!Session().update_all();
    }

    MonoTime t = MonoTime((cast(long)uint.max - 500).msecs.ticks);
    Harness h = create_harness("mdns-test-harness", t);
    scope(exit) free(h);
    Responder r = Responder(h);
    h.cancel = &r.cancel;
    h.remove = &r.remove;
    h.close = &r.close;
    assert(before(uint.max, 0) && !before(0, uint.max));
    assert(!recent(t.ticks, (t + (1L << 32).msecs).ticks));

    static void run(ref Responder r, ref MonoTime t, Duration span)
    {
        for (Duration d; d < span; d += 50.msecs)
        {
            t += 50.msecs;
            r.tick(t);
        }
    }

    static size_t query(ref Responder r, Harness h, BaseInterface link, MonoTime t, const(char)[] name, DNSType type, ushort port = mdns_port, const(char)[] known = null, uint known_ttl = 0, DNSClass known_class = DNSClass.IN, bool qu = false, IPv6Addr querier = IPv6AddrLit!"fe80::99")
    {
        ubyte[512] buffer;
        ubyte[max_name] owner, target;
        DNSWriter w = DNSWriter(buffer[], 77, 0);
        w.question(wire(name, owner), type, cast(ushort)(DNSClass.IN | (qu ? 0x8000 : 0)));
        if (known)
        {
            size_t at = w.record(wire(name, owner), DNSType.PTR, known_class, known_ttl);
            w.put_name(wire(known, target));
            w.end_record(DNSSection.answer, at);
        }
        InetAddress from = InetAddress(querier, port, 0, querier.is_link_local ? link.scope_id : 0);
        InetAddress to = InetAddress(mdns_address, mdns_port, 0, link.scope_id);
        size_t before = h.sent.length;
        r.receive(w.message(), from, to, link, t);
        return before;
    }

    static void respond(ref Responder r, BaseInterface link, MonoTime t, const(char)[] name, IPv6Addr claimed, InetAddress from, DNSClass class_ = DNSClass.IN, IPv6Addr to = mdns_address, size_t length = 16)
    {
        ubyte[512] buffer;
        ubyte[max_name] owner;
        DNSWriter w = DNSWriter(buffer[], 0, DNSFlags.QR | DNSFlags.AA);
        size_t at = w.record(wire(name, owner), DNSType.AAAA, cast(ushort)(class_ | 0x8000), 120);
        ubyte[16] b = address_bytes(claimed);
        w.bytes(b[0 .. length]);
        w.end_record(DNSSection.answer, at);
        r.receive(w.message(), from, InetAddress(to, mdns_port, 0, link.scope_id), link, t);
    }

    struct Listener
    {
    nothrow @nogc:

        Responder* responder;
        MDNSRequest* other;
        Listener* follow;
        Link destroy;
        BaseInterface link;
        Array!ubyte data;
        DNSType type;
        uint ttl;
        uint records;
        ulong types;
        uint finished;

        void result(const(MDNSResult)* value)
        {
            if (!value)
            {
                ++finished;
                if (follow)
                    responder.request(data[], DNSType.SRV, link, Duration(), &follow.result);
                follow = null;
                return;
            }
            ++records;
            if (value.type < 64)
                types |= 1UL << value.type;
            if (other)
            {
                responder.cancel(other);
                other = null;
            }
            if (follow)
            {
                responder.request(value.data, DNSType.SRV, cast(BaseInterface)value.link, Duration(), &follow.result);
                responder.request(value.name, value.type, cast(BaseInterface)value.link, Duration(), &follow.result);
                follow = null;
            }
            link = cast(BaseInterface)value.link;
            type = value.type;
            ttl = value.ttl;
            data.clear();
            data ~= value.data;
            if (destroy)
            {
                destroy.destroy();
                destroy = null;
            }
        }
    }

    {
        MonoTime time = t;
        Harness net = create_harness("mdns-browse", time);
        scope(exit) free(net);
        Responder browser = Responder(net);
        Listener a, b;
        b.responder = &browser;
        enum subtype = "_L123._sub._matterc._udp.local";
        ubyte[max_name] owner, instance, host;
        auto name = wire(subtype, owner);
        auto target = wire("lamp._matterc._udp.local", instance);
        auto device = wire("lamp.local", host);
        auto pub = browser.open(link_a, &net.event);
        assert(browser.add_service(pub, "ours", "_matterc._udp", null, 5540, null, null, 120.seconds));
        assert(browser.publish(pub));
        run(browser, time, 3.seconds);
        assert(net.seen.length == 1);
        net.sent.clear();
        assert(!browser.request(name[0 .. $ - 1], DNSType.PTR, link_a, Duration(), &a.result));
        auto watch = browser.request(name, DNSType.PTR, link_a, Duration(), &a.result);
        auto second = browser.request(name, DNSType.PTR, link_b, 4.seconds, &b.result);
        assert(watch && second && net.joined.length == 2);
        watch.question.due = second.question.due = browser.now + 150;
        run(browser, time, 150.msecs);
        assert(net.sent.length == 2 && net.sent[0].link is link_b && net.sent[1].link is link_a);
        query(browser, net, link_a, time, subtype, DNSType.PTR, mdns_port, "lamp._matterc._udp.local", 120);
        assert(!a.records && !b.records);

        InetAddress from = InetAddress(IPv6AddrLit!"fe80::99", mdns_port);
        InetAddress group = InetAddress(mdns_address, mdns_port);
        ubyte[512] buf;
        DNSWriter w = DNSWriter(buf[], 0, DNSFlags.QR);
        size_t at = w.record(name, DNSType.PTR, DNSClass.IN, 6);
        w.put_name(target);
        assert(w.length - at < target.length);
        w.end_record(DNSSection.answer, at);
        browser.receive(w.message(), from, group, link_a, time);
        assert(a.records == 1 && a.link is link_a && a.data[] == target && !b.records);
        run(browser, time, 1.seconds);
        uint ttl;
        assert(net.has(3, subtype, DNSType.PTR, DNSSection.answer, &ttl) && ttl == 5);
        run(browser, time, 2.seconds);
        assert(net.sent.length == 6 && !net.has(5, subtype, DNSType.PTR));
        browser.cancel(second);
        browser.receive(w.message(), from, group, link_a, time);
        auto late = browser.request(name, DNSType.PTR, link_a, 1.seconds, &b.result);
        run(browser, time, 150.msecs);
        assert(net.sent.length == 7 && !net.has(6, subtype, DNSType.PTR));
        browser.receive(w.message(), from, group, link_a, time);
        assert(a.records == 3 && b.records == 1 && b.data[] == target);
        b.other = watch;
        w = DNSWriter(buf[], 0, DNSFlags.QR);
        at = w.record(name, DNSType.PTR, DNSClass.IN, 0);
        w.put_name(target);
        w.end_record(DNSSection.answer, at);
        at = w.record(name, DNSType.PTR, DNSClass.IN, 15);
        w.put_name(target);
        w.end_record(DNSSection.authority, at);
        browser.receive(w.message(), from, group, link_a, time);
        assert(!b.ttl && b.records == 2 && a.records == 3);
        run(browser, time, 1.seconds);
        assert(b.finished == 1 && !a.finished && !browser.requests && net.left.length == 1);

        auto srv = browser.request(target, DNSType.SRV, link_a, Duration(), &a.result);
        auto txt = browser.request(target, DNSType.TXT, link_a, Duration(), &a.result);
        auto addr = browser.request(device, DNSType.AAAA, link_a, Duration(), &a.result);
        browser.close(pub);
        assert(net.left.length == 1);
        run(browser, time, 150.msecs);
        size_t sent = net.sent.length;
        w = DNSWriter(buf[], 0, DNSFlags.QR);
        at = w.record(target, DNSType.SRV, DNSClass.IN | 0x8000, 120);
        w.bytes([0, 0, 0, 0, 21, 164]);
        w.put_name(device);
        w.end_record(DNSSection.answer, at);
        browser.receive(w.message(), from, group, link_a, time);
        assert(a.type == DNSType.SRV && a.data[6 .. $] == device);
        static immutable ubyte[] binary = [3, 0, 255, 1];
        w = DNSWriter(buf[], 0, DNSFlags.QR);
        at = w.record(target, DNSType.TXT, DNSClass.IN | 0x8000, 120);
        w.bytes(binary);
        w.end_record(DNSSection.answer, at);
        browser.receive(w.message(), from, group, link_a, time);
        assert(a.type == DNSType.TXT && a.data[] == binary);
        respond(browser, link_a, time, "lamp.local", IPv6AddrLit!"fe80::99", from);
        assert(a.type == DNSType.AAAA && a.link is link_a && a.data.length == 16);
        run(browser, time, 3.seconds);
        assert(net.sent.length == sent);
        browser.cancel(srv);
        browser.cancel(txt);
        browser.cancel(addr);
        assert(!browser.links && net.left.length == 2);

        {
            Listener first, peer, joined;
            first.responder = &browser;
            browser.request(name, DNSType.PTR, link_a, Duration(), &peer.result);
            browser.request(name, DNSType.PTR, link_a, 1.seconds, &first.result);
            run(browser, time, 150.msecs);
            sent = net.sent.length;
            first.follow = &joined;
            ubyte[512] burst;
            DNSWriter answers = DNSWriter(burst[], 0, DNSFlags.QR);
            foreach (label; [ target, device ])
            {
                at = answers.record(name, DNSType.PTR, DNSClass.IN | 0x8000, 120);
                answers.put_name(label);
                answers.end_record(DNSSection.answer, at);
            }
            browser.receive(answers.message(), from, group, link_a, time);
            assert(first.records == 2 && peer.records == 2 && !joined.records);
            run(browser, time, 150.msecs);
            assert(net.sent.length == sent + 2, "requests made in a handler send their own queries");
            foreach (i; sent .. sent + 2)
            {
                DNSReader rd;
                DNSQuestion asked;
                assert(rd.open(net.sent[i].message[]) && !rd.count[DNSSection.answer] && rd.question(asked));
                assert(name_equal(rd.message, asked.name, asked.type == DNSType.SRV ? target : name));
            }
            browser.receive(answers.message(), from, group, link_a, time);
            assert(joined.records == 2);
            while (browser.requests.deadline == 0 && browser.requests.next)
                browser.cancel(browser.requests);
            first.follow = &joined;
            run(browser, time, 1.seconds);
            assert(first.finished == 1 && browser.requests && browser.requests.question.type == DNSType.SRV, "a handler can retry from its final result");
            while (browser.requests)
                browser.cancel(browser.requests);

            {
                Listener quitter, before, after, next;
                quitter.responder = &browser;
                browser.request(name, DNSType.PTR, link_a, Duration(), &before.result);
                quitter.other = browser.request(name, DNSType.PTR, link_a, Duration(), &quitter.result);
                browser.request(name, DNSType.PTR, link_a, Duration(), &after.result);
                quitter.follow = &next;
                browser.receive(answers.message(), from, group, link_a, time);
                assert(quitter.records == 1 && before.records == 2 && after.records == 2 && !next.records);
                browser.receive(answers.message(), from, group, link_a, time);
                assert(quitter.records == 1 && !quitter.finished && before.records == 4 && next.records == 2);
                while (browser.requests)
                    browser.cancel(browser.requests);

                foreach (replace; 0 .. 2)
                {
                    quitter = Listener(&browser);
                    next = Listener();
                    quitter.other = browser.request(name, DNSType.PTR, link_a, Duration(), &quitter.result);
                    quitter.follow = replace ? &next : null;
                    size_t left = net.left.length;
                    browser.receive(answers.message(), from, group, link_a, time);
                    assert(quitter.records == 1 && !quitter.finished && !next.records);
                    assert(net.left.length == left + 1 && !browser.links == !replace, "cancelling the last request releases its link");
                }
                browser.receive(answers.message(), from, group, link_a, time);
                assert(quitter.records == 1 && next.records == 2);
                while (browser.requests)
                    browser.cancel(browser.requests);
            }

            {
                Listener any;
                MDNSRequest* every = browser.request(device, DNSType.ANY, link_a, Duration(), &any.result);
                run(browser, time, 150.msecs);
                respond(browser, link_a, time, "lamp.local", IPv6AddrLit!"fe80::99", from);
                assert(any.records == 1 && any.type == DNSType.AAAA);
                sent = net.sent.length;
                run(browser, time, 3.seconds);
                assert(net.sent.length > sent && net.has(net.sent.length - 1, "lamp.local", DNSType.AAAA), "one type does not complete ANY");
                DNSWriter v4 = DNSWriter(burst[], 0, DNSFlags.QR);
                at = v4.record(device, DNSType.A, DNSClass.IN | 0x8000, 120);
                v4.bytes([10, 0, 0, 1]);
                v4.end_record(DNSSection.answer, at);
                browser.receive(v4.message(), from, group, link_a, time);
                assert(any.records == 2 && any.type == DNSType.A);
                browser.cancel(every);
            }

            MDNSRequest* distant = browser.request(name, DNSType.PTR, link_a, 8640000.seconds, &first.result);
            distant.question.interval = 0;
            browser.rearm();
            assert(browser.scheduled, "a deadline past the millisecond range still has a timer");
            browser.cancel(distant);
            assert(!browser.links);
        }

        {
            import manager.console : Console, StringSession;
            import urt.string : contains;
            import urt.variant : Variant;

            Console* console = alloc!Console(null, StringLit!"test.mdns.browse");
            scope(exit) free(console);
            MDNSModule commands;
            console.register_command!(MDNSModule.browse, "browse")("/protocol/mdns", &commands);
            auto session = console.createSession!StringSession();
            mdns.start(net);
            Variant value;
            assert(!console.execute(session, "/protocol/mdns/browse type=_matterc.._udp interface=mdns-test-a", value));
            assert(session.getOutput().contains("Invalid service type") && !mdns.links);

            CommandState command = console.execute(session, "/protocol/mdns/browse type=_matterc._udp interface=mdns-test-a timeout=1s", value);
            assert(command && mdns.requests && !mdns.requests.next);
            ubyte[max_name] service;
            ubyte[512] reply;
            DNSWriter answers = DNSWriter(reply[], 0, DNSFlags.QR);
            at = answers.record(wire("_matterc._udp.local", service), DNSType.PTR, DNSClass.IN, 120);
            answers.put_name(target);
            answers.end_record(DNSSection.answer, at);
            at = answers.record(target, DNSType.SRV, DNSClass.IN, 120);
            answers.bytes([0, 0, 0, 0, 21, 164]);
            answers.put_name(device);
            answers.end_record(DNSSection.additional, at);
            at = answers.record(target, DNSType.TXT, DNSClass.IN, 120);
            answers.bytes(cast(const(ubyte)[])"\x04D=\x1b1\x00\x09bad");
            answers.end_record(DNSSection.additional, at);
            foreach (text; [ "\x00", "\x01a\x00" ])
            {
                at = answers.record(target, DNSType.TXT, DNSClass.IN, 120);
                answers.bytes(cast(const(ubyte)[])text);
                answers.end_record(DNSSection.additional, at);
            }
            at = answers.record(device, DNSType.AAAA, DNSClass.IN, 0);
            answers.bytes(address_bytes(IPv6AddrLit!"fe80::99")[]);
            answers.end_record(DNSSection.additional, at);
            at = answers.record(target, DNSType.NSEC, DNSClass.IN, 120);
            answers.bytes([0]);
            answers.end_record(DNSSection.additional, at);
            session.clearOutput();
            mdns.receive(answers.message(), from, group, link_a, time);
            assert(session.getOutput() ==
                "_matterc._udp.local 120 PTR lamp._matterc._udp.local\n" ~
                "lamp._matterc._udp.local 120 SRV lamp.local:5540\n" ~
                "lamp._matterc._udp.local 120 TXT \"D=?1\" \"\"\n" ~
                "lamp._matterc._udp.local 120 TXT \"\"\n" ~
                "lamp._matterc._udp.local 120 TXT \"a\" \"\"\n" ~
                "lamp.local 0 AAAA fe80::99\n" ~
                "lamp._matterc._udp.local 120 type 47\n");
            assert(command.update() == CommandCompletionState.in_progress);
            run(mdns, time, 1050.msecs);
            assert(command.update() == CommandCompletionState.finished && !mdns.requests);
            free(command);

            command = console.execute(session, "/protocol/mdns/browse type=_matterc._udp interface=mdns-test-a timeout=0s", value);
            assert(command && mdns.requests && !mdns.requests.deadline);
            command.request_cancel();
            assert(command.update() == CommandCompletionState.finished && !mdns.links);
            free(command);
            mdns.stop();
            console.destroy_session(session);
            Collection!Session().update_all();
        }

        Link temp = Collection!Link().create("mdns-destroy");
        a.destroy = temp;
        browser.request(target, DNSType.TXT, temp, Duration(), &a.result);
        at = w.record(device, DNSType.AAAA, DNSClass.IN, 120);
        w.bytes(address_bytes(IPv6AddrLit!"fe80::99")[]);
        w.end_record(DNSSection.additional, at);
        browser.receive(w.message(), from, group, temp, time);
        run(browser, time, 50.msecs);
        assert(a.finished == 1 && !browser.links && !browser.requests);
        browser.stop();
        temp = Collection!Link().create("mdns-wait");
        browser.request(name, DNSType.PTR, temp, Duration(), &a.result);
        browser.request(name, DNSType.PTR, link_b, 1.seconds, &b.result);
        assert(browser.scheduled);
        temp.destroy();
        browser.tick(getTime());
        assert(a.finished == 2 && b.finished == 1);
        browser.tick(getTime() + 2.seconds);
        assert(b.finished == 2 && !browser.links && !browser.scheduled);
    }

    struct Burst
    {
    nothrow @nogc:

        ulong seen;

        void result(const(MDNSResult)* value)
        {
            if (!value || value.type != DNSType.PTR || value.section != DNSSection.answer)
                return;
            const(char)[] label = cast(const(char)[])value.data[1 .. 1 + value.data[0]];
            uint n;
            foreach (c; label[4 .. $])
                n = n * 10 + c - '0';
            seen = value.ttl ? seen | 1UL << n : seen & ~(1UL << n);
        }
    }

    InetAddress[1] addrs = [ InetAddress(IPv6AddrLit!"fe80::1", 0) ];
    {
        MonoTime time = t;
        Harness mine = create_harness("mdns-own", time);
        scope(exit) free(mine);
        Responder both = Responder(mine);
        MDNSAdvert* advert = both.open(link_a, &mine.event);
        assert(both.add_service(advert, "light", "_matter._tcp", both.add_host(advert, "thread", addrs[], 120.seconds), 5540, null, null, 120.seconds));
        assert(both.publish(advert));
        run(both, time, 4.seconds);

        ubyte[max_name] kind, instance;
        Listener lookup, watch;
        assert(both.request(wire("_matter._tcp.local", kind), DNSType.PTR, link_a, 3.seconds, &lookup.result));
        MDNSRequest* watching = both.request(wire("_matter._tcp.local", kind), DNSType.PTR, link_a, Duration(), &watch.result);
        run(both, time, 3500.msecs);
        enum ulong service_types = 1UL << DNSType.PTR | 1UL << DNSType.SRV | 1UL << DNSType.TXT | 1UL << DNSType.AAAA;
        assert(lookup.finished == 1 && (lookup.types & service_types) == service_types && watch.types == lookup.types && watch.records == lookup.records);

        MDNSAdvert* later = both.open(link_a, &mine.event);
        assert(both.add_service(later, "second", "_matter._tcp", null, 5541, null, null, 120.seconds) && both.publish(later));
        run(both, time, 2.seconds);
        assert(watch.records > lookup.records, "a watch hears a service that arrives later");
        both.close(later);
        both.tick(time);
        assert(watch.ttl == 0, "and its goodbye");

        // what waits for the next tick is lost with the server
        uint heard = watch.records;
        later = both.open(link_a, &mine.event);
        both.add_service(later, "third", "_matter._tcp", null, 5542, null, null, 120.seconds);
        both.publish(later);
        run(both, time, 2.seconds);
        assert(watch.records > heard);
        heard = watch.records;
        both.close(later);
        assert(both.links.looped.length);
        both.stop();
        both.start(mine);
        both.tick(time);
        assert(!both.links.looped.length && watch.records == heard);
        run(both, time, 4.seconds);
        assert(watch.records > heard, "announced again");

        // more in one go than is kept until the next tick
        MDNSAdvert* many = both.open(link_a, &mine.event);
        ubyte[201] text = 'x';
        text[0] = 200;
        foreach (i; 0 .. 60)
            assert(both.add_service(many, tconcat("many", i), "_burst._tcp", null, cast(ushort)(6000 + i), text[], null, 120.seconds));
        Burst burst;
        MDNSRequest* bursting = both.request(wire("_burst._tcp.local", kind), DNSType.PTR, link_a, Duration(), &burst.result);
        later = both.open(link_a, &mine.event);
        foreach (i; 0 .. 20)
            assert(both.add_service(later, tconcat("some", i), "_leave._tcp", null, 5545, text[], null, 120.seconds));
        Burst parting;
        MDNSRequest* departures = both.request(wire("_leave._tcp.local", kind), DNSType.PTR, link_a, Duration(), &parting.result);
        both.publish(later);
        run(both, time, 80.seconds); // an old watch hardly asks any more
        assert(both.publish(many));
        while (!both.links.missed)
            run(both, time, 5.msecs);
        assert(parting.seen == (1UL << 20) - 1);
        both.close(later);
        assert(both.links.missed);
        both.tick(time);
        assert(!parting.seen, "goodbyes get through when the rest doesn't");
        both.cancel(departures);
        foreach (_; 0 .. 400)
        {
            run(both, time, 50.msecs);
            assert(both.links.looped.length <= max_looped);
        }
        assert(burst.seen == (1UL << 60) - 1, "the rest came with a later question");
        Listener after;
        assert(both.request(wire("many59._burst._tcp.local", kind), DNSType.SRV, link_a, 3.seconds, &after.result));
        run(both, time, 3500.msecs);
        assert(after.types & 1UL << DNSType.SRV);
        both.cancel(bursting);
        both.close(many);
        both.cancel(watching);
        both.close(advert);
        assert(!both.links);

        // nor does it reach a link that takes the place of the one it was sent on
        Link old = Collection!Link().create("mdns-own-link");
        advert = both.open(old, &mine.event);
        both.add_service(advert, "old", "_matter._tcp", null, 5543, null, null, 120.seconds);
        both.publish(advert);
        run(both, time, 4.seconds);
        watch = Listener.init;
        assert(both.request(wire("_matter._tcp.local", kind), DNSType.PTR, old, Duration(), &watch.result));
        run(both, time, 2.seconds);
        assert(watch.records);
        MDNSAdvert* leaving = both.open(old, &mine.event);
        both.add_service(leaving, "leaving", "_matter._tcp", null, 5544, null, null, 120.seconds);
        both.publish(leaving);
        run(both, time, 2.seconds);
        both.close(leaving);
        assert(both.links.looped.length);
        old.destroy();
        both.close(advert);
        Link replacement = Collection!Link().create("mdns-own-link");
        both.links.zone = replacement.scope_id;
        Listener fresh;
        watching = both.request(wire("_matter._tcp.local", kind), DNSType.PTR, replacement, Duration(), &fresh.result);
        both.tick(time);
        run(both, time, 2.seconds);
        assert(watch.finished == 1 && !fresh.records);
        both.cancel(watching);
        assert(!both.links);
        replacement.destroy();
    }
    {
        Responder offline;
        Harness net = create_harness("mdns-test-net", t);
        scope(exit) free(net);
        net.label = "kitchen";
        MDNSAdvert* operational = offline.open(link_a, &net.event);
        MDNSAdvert* commissioning = offline.open(link_a, &net.event);
        MDNSService* normal = offline.add_service(operational, "stable", "_matter._tcp", null, 5540, null, null, 120.seconds);
        assert(normal && offline.publish(operational));
        assert(offline.add_service(commissioning, "window", "_matterc._udp", null, 5540, null, null, 120.seconds));
        assert(offline.publish(commissioning));
        assert(!net.sent.length && !net.seen.length && !offline.scheduled);
        net.excluded = link_a;
        offline.start(net);
        assert(!net.joined.length && !offline.scheduled);
        offline.stop();
        net.excluded = null;
        net.refused = link_b;
        MDNSAdvert* delayed = offline.open(link_b, &net.event);
        assert(offline.add_host(delayed, "delayed", addrs[], 120.seconds) && offline.publish(delayed));
        offline.start(net);
        run(offline, t, 3500.msecs);
        assert(net.seen.length == 2 && net.seen[0].event == MDNSEvent.established && net.seen[1].event == MDNSEvent.established);
        assert(delayed.phase == Phase.waiting);
        net.refused = null;
        offline.addresses_changed(t);
        run(offline, t, 3500.msecs);
        assert(net.seen.length == 3 && net.seen[2].pub is delayed && net.seen[2].event == MDNSEvent.established);
        offline.close(delayed);
        ubyte[max_name] target;
        assert(normal.srv[6 .. $] == wire("kitchen.local", target));
        offline.stop();
        assert(net.count(true, true) && !net.armed);
        net.seen.clear();
        offline.close(commissioning);
        assert(offline.add_host(operational, "cancelled", addrs[], 120.seconds));
        offline.cancel(operational);
        net.label = "upstairs";
        size_t first = net.sent.length;
        offline.start(net);
        run(offline, t, 3500.msecs);
        assert(net.seen.length == 1 && net.seen[0].pub is operational && net.seen[0].event == MDNSEvent.established);
        assert(normal.srv[6 .. $] == wire("upstairs.local", target));
        query(offline, net, link_a, t, "_matterc._udp.local", DNSType.PTR);
        run(offline, t, 200.msecs);
        foreach (i; first .. net.sent.length)
            assert(!net.has(i, "_matterc._udp.local", DNSType.PTR) && !net.has(i, "window._matterc._udp.local", DNSType.SRV));
        net.seen.clear();
        offline.link_signal(link_a, StateSignal.link_down);
        static immutable const(char)[][1] changed = [ "_new" ];
        first = net.sent.length;
        assert(offline.update_service(normal, 8888, null, 90.seconds));
        assert(offline.set_subtypes(normal, changed[]));
        run(offline, t, 1500.msecs);
        assert(net.sent.length == first && !net.seen.length && !offline.scheduled);
        net.failing = true;
        offline.link_signal(link_a, StateSignal.link_up);
        run(offline, t, 1500.msecs);
        assert(!net.seen.length && offline.scheduled);
        IPv6Address late = Collection!IPv6Address().create("mdns-test-late");
        late.address = IPv6NetworkAddress(IPv6AddrLit!"fe80::77", 64);
        late.iface = link_a;
        offline.addresses_changed(t);
        net.failing = false;
        run(offline, t, 4500.msecs);
        assert(!offline.scheduled && normal.srv[4] == 0x22 && normal.srv[5] == 0xb8);
        assert(net.has(net.sent.length - 1, "_new._sub._matter._tcp.local", DNSType.PTR));
        ubyte[16] expected = address_bytes(late.address.addr);
        assert(net.has(first, "upstairs.local", DNSType.AAAA, DNSSection.authority, null, null, expected[]), "probe uses the address assigned during recovery");
        assert(net.has(first + probe_count, "upstairs.local", DNSType.AAAA, DNSSection.answer, null, null, expected[]));
        first = query(offline, net, link_a, t, "upstairs.local", DNSType.AAAA);
        assert(net.has(first, "upstairs.local", DNSType.AAAA, DNSSection.answer, null, null, expected[]));
        Collection!IPv6Address().remove(late);
        free(late);
        assert(net.seen.length == 1 && net.seen[0].event == MDNSEvent.established);
        net.seen.clear();
        offline.link_signal(link_a, StateSignal.link_down);
        offline.link_signal(link_a, StateSignal.link_up);
        offline.close(operational);
        run(offline, t, 1500.msecs);
        assert(!net.seen.length && !offline.scheduled);
        offline.stop();
        Link lost = Collection!Link().create("mdns-test-lost");
        MDNSAdvert* stranded = offline.open(lost, &net.event);
        assert(offline.add_host(stranded, "absent", addrs[], 120.seconds) && offline.publish(stranded));
        lost.destroy();
        offline.start(net);
        run(offline, t, 1500.msecs);
        assert(net.seen.length == 1 && net.seen[0].event == MDNSEvent.failed);
        assert(offline.add_host(stranded, "later", addrs[], 120.seconds) && offline.publish(stranded));
        run(offline, t, 100.msecs);
        assert(net.seen.length == 2 && net.seen[1].event == MDNSEvent.failed);
        offline.close(stranded);
        offline.stop();
    }

    {
        Harness net = create_harness("mdns-test-net", t);
        scope(exit) free(net);
        Responder bounce = Responder(net);
        MDNSAdvert* advert = bounce.open(link_a, &net.event);
        MDNSHost* prior = bounce.add_host(advert, "prior", addrs[], 120.seconds);
        assert(prior && bounce.publish(advert));
        run(bounce, t, 3500.msecs);
        assert(net.seen.length == 1 && net.seen[0].event == MDNSEvent.established);
        net.seen.clear();
        assert(bounce.add_host(advert, "new", addrs[], 120.seconds) && bounce.publish(advert));
        bounce.link_signal(link_a, StateSignal.link_down);
        InetAddress[1] replacement = [ InetAddress(IPv6AddrLit!"fe80::42", 0) ];
        assert(bounce.update_host(prior, replacement[], 120.seconds) && !bounce.scheduled);
        bounce.link_signal(link_a, StateSignal.link_up);
        InetAddress other = InetAddress(IPv6AddrLit!"fe80::88", mdns_port, 0, link_a.scope_id);
        respond(bounce, link_a, t, "new.local", other._a.ipv6.addr, other);
        run(bounce, t, 3500.msecs);
        assert(net.seen.length == 2 && net.seen[0].event == MDNSEvent.conflict && !net.seen[0].host && !net.seen[0].service);
        assert(net.seen[1].event == MDNSEvent.established && !bounce.scheduled);
        assert(net.has(net.sent.length - 1, "prior.local", DNSType.AAAA));
        assert(prior.addrs[] == address_bytes(replacement[0]._a.ipv6.addr)[]);
        assert(bounce.update_host(prior, addrs[], 120.seconds));
        net.seen.clear();
        bounce.link_signal(link_a, StateSignal.link_down);
        bounce.link_signal(link_a, StateSignal.link_up);
        respond(bounce, link_a, t, "prior.local", other._a.ipv6.addr, other);
        run(bounce, t, 1500.msecs);
        assert(net.seen.length == 1 && net.seen[0].event == MDNSEvent.conflict && net.seen[0].host is prior);
        assert(prior.item.state == ItemState.withdrawn);
        bounce.remove(prior);
        bounce.close(advert);
    }

    MDNSAdvert* pub = r.open(link_a, &h.event);
    assert(pub);
    static immutable ubyte[6] txt = [ 5, 'C', 'M', '=', '1', 0 ];
    static immutable const(char)[][1] subs = [ "_L3840" ];

    InetAddress[1] with_port = [ InetAddress(IPAddr.loopback, 1) ];
    assert(!r.add_host(pub, "v4", with_port[], 120.seconds));
    MDNSHost* host = r.add_host(pub, "dev", addrs[], 120.seconds);
    char[245] longest_type = 'x';
    longest_type[63] = longest_type[127] = longest_type[191] = '.';
    assert(!r.add_service(pub, "x", longest_type[], host, 1, null, subs[], 120.seconds),
        "a name that fits an instance can overflow a subtype owner");
    MDNSService* svc = r.add_service(pub, "AB.CD", "_matterc._udp", host, 5540, txt[0 .. 5], subs[], 4500.seconds);
    assert(host && svc);
    assert(r.publish(pub));
    assert(!r.publish(pub), "one set in flight");
    assert(!h.seen.length && !h.sent.length, "publish neither reports nor sends inline");
    assert(r.scheduled && h.armed && millis(h.armed) == pub.next_probe, "the first probe is the only deadline");
    InetAddress peer = InetAddress(IPv6AddrLit!"fe80::55", mdns_port, 0, link_a.scope_id);
    respond(r, link_a, t, "dev.local", peer._a.ipv6.addr, peer, DNSClass.IN, mdns_address, 15);
    assert(pub.phase == Phase.probing, "a short AAAA cannot interrupt probing");
    run(r, t, 300.msecs);
    assert(h.count(false, false) >= 1 && !h.seen.length);
    run(r, t, 800.msecs);
    assert(h.count(false, false) == 3);
    assert(h.seen.length == 1 && h.seen[0].event == MDNSEvent.established && h.seen[0].pub is pub && !h.seen[0].host && !h.seen[0].service);
    assert(h.count(true, false) >= 1);
    size_t first_announce = 3;
    assert(h.has(first_announce, "AB\\.CD._matterc._udp.local", DNSType.SRV));
    assert(h.has(first_announce, "_L3840._sub._matterc._udp.local", DNSType.PTR));
    assert(h.has(first_announce, "dev.local", DNSType.AAAA));
    assert(h.sent[first_announce].dst == InetAddress(mdns_address, mdns_port, 0, link_a.scope_id));
    run(r, t, 1500.msecs);
    assert(h.count(true, false) == 2, "two announcements");
    h.seen.clear();
    run(r, t, 1000.msecs);
    assert(!r.scheduled, "nothing pending leaves no timer");
    assert(!r.update_host(host, with_port[], 120.seconds));

    respond(r, link_a, t, "dev.local", peer._a.ipv6.addr, peer, DNSClass.IN, mdns_address, 15);
    assert(host.item.state == ItemState.live, "a short AAAA cannot withdraw a host");
    h.failing = true;
    size_t at = query(r, h, link_a, t, "dev.local", DNSType.AAAA);
    h.failing = false;
    assert(h.sent.length == at);
    query(r, h, link_a, t, "dev.local", DNSType.AAAA);
    assert(h.sent.length == at + 1, "a failed multicast does not count");
    run(r, t, 1100.msecs);
    at = query(r, h, link_a, t, "_matterc._udp.local", DNSType.PTR);
    assert(h.sent.length == at);
    run(r, t, 200.msecs);
    assert(h.sent.length == at + 1);
    assert(h.has(at, "_matterc._udp.local", DNSType.PTR));
    assert(h.has(at, "AB\\.CD._matterc._udp.local", DNSType.SRV, DNSSection.additional));
    assert(h.has(at, "AB\\.CD._matterc._udp.local", DNSType.TXT, DNSSection.additional));
    assert(h.has(at, "dev.local", DNSType.AAAA, DNSSection.additional));

    at = query(r, h, link_a, t, "_matterc._udp.local", DNSType.PTR);
    run(r, t, 200.msecs);
    assert(h.sent.length == at, "rate limited");
    at = query(r, h, link_a, t, "_L3840._sub._matterc._udp.local", DNSType.PTR);
    run(r, t, 200.msecs);
    assert(h.sent.length == at + 1 && !h.has(at, "dev.local", DNSType.AAAA, DNSSection.additional), "do not repeat additionals");
    at = query(r, h, link_a, t, "dev.local", DNSType.AAAA);
    assert(h.sent.length == at, "an additional also limits a direct answer");
    run(r, t, 1000.msecs);
    at = query(r, h, link_a, t, "_matterc._udp.local", DNSType.PTR, mdns_port, "AB\\.CD._matterc._udp.local", 4000);
    run(r, t, 200.msecs);
    assert(h.sent.length == at);
    at = query(r, h, link_a, t, "_matterc._udp.local", DNSType.PTR, mdns_port, "AB\\.CD._matterc._udp.local", 4000, cast(DNSClass)3);
    run(r, t, 200.msecs);
    assert(h.sent.length == at + 1, "an answer of another class is not known");

    uint ttl;
    bool flush;
    at = query(r, h, link_a, t, "dev.local", DNSType.AAAA, 40_000);
    assert(h.sent.length == at + 1 && h.sent[at].dst._a.ipv6.port == 40_000);
    assert(h.has(at, "dev.local", DNSType.AAAA, DNSSection.answer, &ttl, &flush) && ttl == 10 && !flush);
    {
        DNSReader rd;
        assert(rd.open(h.sent[at].message[]) && rd.id == 77 && rd.count[DNSSection.question] == 1);
    }

    {
        IPv6Address prefix = Collection!IPv6Address().create("mdns-test-prefix");
        scope(exit)
        {
            Collection!IPv6Address().remove(prefix);
            free(prefix);
        }
        prefix.address = IPv6NetworkAddress(IPv6AddrLit!"2001:db8:4::1", 64);
        prefix.iface = link_a;
        run(r, t, 1100.msecs);
        static immutable IPv6Addr[3] queriers = [ IPv6AddrLit!"fe80::99", IPv6AddrLit!"2001:db8:4::99", IPv6AddrLit!"2001:db8:5::99" ];
        foreach (i, querier; queriers)
        {
            at = query(r, h, link_a, t, "dev.local", DNSType.AAAA, mdns_port, null, 0, DNSClass.IN, true, querier);
            assert(h.sent.length == at + 1 && h.has(at, "dev.local", DNSType.AAAA));
            assert(h.sent[at].dst._a.ipv6.addr == (i < 2 ? querier : mdns_address) && h.sent[at].dst._a.ipv6.port == mdns_port);
        }
        run(r, t, 1100.msecs);
    }

    at = query(r, h, link_b, t, "dev.local", DNSType.AAAA);
    run(r, t, 200.msecs);
    assert(h.sent.length == at);

    MDNSService* rival = r.add_service(pub, "taken", "_matterc._udp", host, 5541, null, null, 4500.seconds);
    assert(rival && r.publish(pub));
    {
        ubyte[512] buffer;
        ubyte[max_name] owner, target;
        DNSWriter w = DNSWriter(buffer[], 0, DNSFlags.QR | DNSFlags.AA);
        size_t rec = w.record(wire("taken._matterc._udp.local", owner), DNSType.SRV, DNSClass.IN | 0x8000, 120);
        w.bytes(cast(const(ubyte)[])"\x00\x00\x00\x00\x27\x0F");
        w.put_name(wire("other.local", target));
        w.end_record(DNSSection.answer, rec);
        r.receive(w.message(), InetAddress(IPv6AddrLit!"fe80::77", mdns_port, 0, link_a.scope_id), InetAddress(mdns_address, mdns_port, 0, link_a.scope_id), link_a, t);
    }
    run(r, t, 1500.msecs);
    assert(h.seen.length == 1 && h.seen[0].event == MDNSEvent.conflict && h.seen[0].pub is pub && !h.seen[0].service);
    h.seen.clear();
    at = query(r, h, link_a, t, "taken._matterc._udp.local", DNSType.SRV);
    run(r, t, 200.msecs);
    assert(h.sent.length == at, "nothing of the rejected set was published");

    MDNSAdvert* pub2 = r.open(link_a, &h.event);
    MDNSHost* host2 = r.add_host(pub2, "proxy", addrs[], 120.seconds);
    MDNSService* svc2 = r.add_service(pub2, "EF", "_matterc._udp", host2, 5540, null, null, 4500.seconds);
    assert(r.publish(pub2));
    run(r, t, 3000.msecs);
    assert(h.seen.length == 1 && h.seen[0].event == MDNSEvent.established && h.seen[0].pub is pub2);
    h.seen.clear();

    at = h.sent.length;
    assert(r.update_service(svc2, 5541, null, 4500.seconds));
    assert(h.sent.length == at, "a unique record's new data flushes the old, so it needs no goodbye");
    run(r, t, 100.msecs);
    assert(h.sent.length == at + 1 && h.has(at, "EF._matterc._udp.local", DNSType.SRV, DNSSection.answer, &ttl, &flush) && ttl == 4500 && flush);
    ubyte[1500] huge;
    at = h.sent.length;
    assert(!r.update_service(svc2, 5542, huge[], 4500.seconds) && h.sent.length == at, "a change that cannot fit is refused whole");
    assert((svc2.srv[4] << 8 | svc2.srv[5]) == 5541);
    run(r, t, 2500.msecs);

    at = h.sent.length;
    query(r, h, link_a, t, "_services._dns-sd._udp.local", DNSType.PTR);
    run(r, t, 200.msecs);
    assert(h.sent.length == at + 1 && h.has(at, "_services._dns-sd._udp.local", DNSType.PTR));
    at = query(r, h, link_a, t, "_services._dns-sd._udp.local", DNSType.PTR);
    run(r, t, 200.msecs);
    assert(h.sent.length == at, "adverts of the same type share the enumeration limit");
    r.remove(&svc.item);
    assert(h.sent.length == at + 1);
    assert(h.has(at, "_matterc._udp.local", DNSType.PTR, DNSSection.answer, &ttl, &flush) && ttl == 0 && !flush);
    assert(h.has(at, "AB\\.CD._matterc._udp.local", DNSType.SRV));
    assert(h.has(at, "_L3840._sub._matterc._udp.local", DNSType.PTR));
    assert(!h.has(at, "_services._dns-sd._udp.local", DNSType.PTR), "still published for the other service");
    assert(!h.has(at, "dev.local", DNSType.AAAA), "the host stays up");

    respond(r, link_a, t, "dev.local", IPv6AddrLit!"fe80::55", InetAddress(IPv6AddrLit!"fe80::55", mdns_port, 0, link_a.scope_id));
    run(r, t, 100.msecs);
    assert(h.seen.length == 1 && h.seen[0].event == MDNSEvent.conflict && h.seen[0].host is host);
    h.seen.clear();
    at = query(r, h, link_a, t, "dev.local", DNSType.AAAA);
    run(r, t, 200.msecs);
    r.remove(&host.item);
    assert(h.sent.length == at, "a withdrawn host is neither answered nor said goodbye to");

    MDNSHost* temporary = r.add_host(pub, "temporary", addrs[], 120.seconds);
    assert(temporary && r.publish(pub));
    run(r, t, 1500.msecs);
    h.seen.clear();
    assert(r.add_service(pub, "waiting", "_matter._tcp", temporary, 5540, null, null, 120.seconds));
    assert(r.add_host(pub2, "first", addrs[], 120.seconds));
    assert(r.publish(pub) && r.publish(pub2));
    pub.next_probe = pub2.next_probe;
    h.remove_on_established = &temporary.item;
    run(r, t, 1500.msecs);
    assert(h.seen.length == 2 && h.seen[0].pub is pub2 && h.seen[0].event == MDNSEvent.established);
    assert(h.seen[1].pub is pub && h.seen[1].event == MDNSEvent.failed, "an earlier callback removed the target");
    h.seen.clear();

    MDNSHost* never = r.add_host(pub, "never", addrs[], 120.seconds);
    assert(never && r.publish(pub));
    r.cancel(pub);
    run(r, t, 1000.msecs);
    assert(!h.seen.length);

    static immutable const(char)[][1] cm = [ "_CM" ];
    IPv6Address own = Collection!IPv6Address().create("mdns-test-own");
    own.address = IPv6NetworkAddress(IPv6AddrLit!"fe80::d", 64);
    own.iface = link_a;
    MDNSAdvert* oper = r.open(link_a, &h.event);
    MDNSService* op = r.add_service(oper, "OP", "_matter._tcp", null, 5540, null, null, 4500.seconds);
    assert(op && r.publish(oper));
    MDNSAdvert* broken = r.open(link_a, &h.event);
    assert(r.add_service(broken, "broken", "_matter._tcp", null, 5540, huge[], null, 120.seconds));
    assert(r.publish(broken));
    run(r, t, 100.msecs);
    assert(h.seen.length == 1 && h.seen[0].pub is broken && h.seen[0].event == MDNSEvent.failed);
    r.close(broken);
    h.seen.clear();
    assert(oper.link.device.item.state == ItemState.probing, "the surviving advert still needs the device probe");
    run(r, t, 3050.msecs);
    assert(h.seen.length == 1 && h.seen[0].event == MDNSEvent.established && h.seen[0].pub is oper);
    h.seen.clear();
    at = query(r, h, link_a, t, "_matter._tcp.local", DNSType.PTR);
    run(r, t, 200.msecs);
    assert(h.sent.length == at + 1 && h.has(at, "OpenWatt.local", DNSType.AAAA, DNSSection.additional));
    respond(r, link_a, t, "OpenWatt.local", IPv6AddrLit!"fe80::66", InetAddress(own.address.addr, mdns_port, 0, link_a.scope_id));
    run(r, t, 50.msecs);
    assert(!h.seen.length && oper.link.device.item.state == ItemState.live, "another program here may use this device's name");

    MDNSAdvert* window = r.open(link_a, &h.event);
    MDNSAdvert* trigger = r.open(link_a, &h.event);
    MDNSService* cw = r.add_service(window, "CW", "_matterc._udp", null, 5540, null, cm[], 4500.seconds);
    assert(cw && r.add_host(trigger, "trigger", addrs[], 120.seconds));
    assert(r.publish(window) && r.publish(trigger));
    window.next_probe = trigger.next_probe;
    h.cancel_on_established = window;
    at = h.sent.length;
    run(r, t, 3000.msecs);
    assert(h.seen.length == 1 && h.seen[0].pub is trigger, "the cancelled set reports nothing");
    foreach (i; at .. h.sent.length)
        assert(!h.has(i, "CW._matterc._udp.local", DNSType.SRV) && !h.has(i, "_CM._sub._matterc._udp.local", DNSType.PTR));
    h.seen.clear();
    at = query(r, h, link_a, t, "OpenWatt.local", DNSType.AAAA);
    assert(h.sent.length == at + 1, "the device host stays for the operational service");

    MDNSHost* mine = r.add_host(pub2, system_hostname[], addrs[], 120.seconds);
    assert(mine && r.publish(pub2));
    run(r, t, 100.msecs);
    assert(h.seen.length == 1 && h.seen[0].event == MDNSEvent.conflict && h.seen[0].pub is pub2, "this device's host name is always held");
    h.seen.clear();

    run(r, t, 1100.msecs);
    at = query(r, h, link_a, t, "_matter._tcp.local", DNSType.PTR);
    assert(h.sent.length == at, "a shared answer waits");
    r.remove(&op.item);
    assert(h.sent.length == at + 2 && h.has(at, "_matter._tcp.local", DNSType.PTR, DNSSection.answer, &ttl) && ttl == 0);
    assert(h.has(at + 1, "OpenWatt.local", DNSType.AAAA, DNSSection.answer, &ttl) && ttl == 0, "the device host leaves with its last service");
    run(r, t, 200.msecs);
    assert(h.sent.length == at + 2, "the deferred answer went with its service");
    version (UseInternalIPStack) {} else
    {
        Harness net = create_harness("mdns-shared-host", t);
        scope(exit) free(net);
        Responder shared_host = Responder(net);
        InetAddress self = InetAddress(own.address.addr, mdns_port, 0, link_a.scope_id);
        InetAddress group = InetAddress(mdns_address, mdns_port, 0, link_a.scope_id);
        MDNSAdvert* contender = shared_host.open(link_a, &net.event);
        assert(shared_host.add_host(contender, "rival", addrs[], 120.seconds) && shared_host.publish(contender));
        run(shared_host, t, 300.msecs);
        assert(contender.phase == Phase.probing && contender.probes_sent);
        respond(shared_host, link_a, t, "rival.local", IPv6AddrLit!"fe80::66", self);
        run(shared_host, t, 100.msecs);
        assert(net.seen.length == 1 && net.seen[0].pub is contender && net.seen[0].event == MDNSEvent.conflict, "a program on this host defends its name");

        MDNSAdvert* taken = shared_host.open(link_a, &net.event);
        assert(shared_host.add_host(taken, "taken", addrs[], 120.seconds) && shared_host.publish(taken));
        run(shared_host, t, 1500.msecs);
        assert(net.seen.length == 2 && net.seen[1].event == MDNSEvent.established);
        respond(shared_host, link_a, t, "taken.local", IPv6AddrLit!"fe80::66", self);
        run(shared_host, t, 100.msecs);
        assert(net.seen.length == 3 && net.seen[2].pub is taken && net.seen[2].event == MDNSEvent.conflict);
        shared_host.close(taken);
        shared_host.close(contender);

        enum Replay { echo, rejoined, repeated, other_link, unicast, late, restarted, replaced }
        foreach (replay; Replay.echo .. cast(Replay)(Replay.max + 1))
        {
            net.sent.clear();
            net.seen.clear();
            Responder sender = Responder(net);
            MDNSAdvert*[2] adverts;
            MDNSService*[2] lamps;
            Link swapped = Collection!Link().create("mdns-swapped");
            swapped.set_kernel_ifindex(11, 11);
            link_b.set_kernel_ifindex(12, 12);
            foreach (i, link; [ swapped, link_b ])
            {
                adverts[i] = sender.open(link, &net.event);
                MDNSHost* stand = sender.add_host(adverts[i], "stand", addrs[], 120.seconds);
                lamps[i] = sender.add_service(adverts[i], "lamp", "_matter._tcp", stand, cast(ushort)(5540 + i), null, null, 120.seconds);
                assert(sender.publish(adverts[i]));
            }
            size_t announced = size_t.max;
            foreach (_; 0 .. 60)
            {
                foreach (i, ref sent; net.sent[])
                    if (announced == size_t.max && sent.link is swapped && net.has(i, "lamp._matter._tcp.local", DNSType.SRV))
                        announced = i;
                if (announced != size_t.max)
                    break;
                run(sender, t, 50.msecs);
            }
            assert(announced != size_t.max, "the service was never announced");
            assert(sender.update_service(lamps[0], 5542, null, 120.seconds));
            net.seen.clear();

            if (replay == Replay.late)
                run(sender, t, 1100.msecs);
            else if (replay == Replay.restarted)
            {
                sender.stop();
                sender.start(net);
            }
            else if (replay == Replay.replaced || replay == Replay.rejoined)
            {
                uint zone = swapped.scope_id;
                sender.close(adverts[0]);
                swapped.destroy();
                swapped = Collection!Link().create("mdns-swapped");
                assert(swapped.scope_id == zone);
                InetAddress[1] elsewhere = [ InetAddress(IPv6AddrLit!"fe80::2", 0) ];
                int adapter = replay == Replay.replaced ? 13 : 11;
                swapped.set_kernel_ifindex(adapter, adapter);
                adverts[0] = sender.open(swapped, &net.event);
                assert(sender.add_host(adverts[0], "stand", elsewhere[], 120.seconds) && sender.publish(adverts[0]));
            }
            const(ubyte)[] packet = net.sent[announced].message[];
            if (replay == Replay.repeated)
                sender.receive(packet, self, group, swapped, t);
            sender.receive(packet, self, replay == Replay.unicast ? self : group, replay == Replay.other_link ? link_b : swapped, t);
            run(sender, t, 50.msecs);

            size_t conflicts;
            foreach (ref seen; net.seen)
            {
                if (seen.event == MDNSEvent.conflict)
                {
                    ++conflicts;
                    assert(seen.pub is adverts[replay == Replay.other_link]);
                }
            }
            assert((conflicts != 0) == (replay > Replay.rejoined), "only the echo of a recent multicast is ours");
            sender.close(adverts[0]);
            sender.close(adverts[1]);
            sender.stop();
            swapped.destroy();
            link_b.set_kernel_ifindex(0);
        }
    }

    Collection!IPv6Address().remove(own);
    free(own);
    r.close(window);
    r.close(trigger);
    r.close(oper);
    h.seen.clear();

    static immutable const(char)[][2] ab = [ "_A", "_B" ];
    assert(r.set_subtypes(svc2, ab[]));
    run(r, t, 2500.msecs);
    static immutable string[2] owners = [ "_A._sub._matterc._udp.local", "_B._sub._matterc._udp.local" ];
    foreach (name; owners)
    {
        at = query(r, h, link_a, t, name, DNSType.PTR);
        run(r, t, 200.msecs);
        assert(h.sent.length == at + 1 && h.has(at, name, DNSType.PTR), "each subtype answers independently");
    }
    at = query(r, h, link_a, t, "_A._sub._matterc._udp.local", DNSType.PTR);
    run(r, t, 200.msecs);
    assert(h.sent.length == at, "the first subtype is still rate limited");

    run(r, t, 1100.msecs);
    query(r, h, link_a, t, owners[0], DNSType.PTR);
    run(r, t, 800.msecs);
    at = query(r, h, link_a, t, owners[1], DNSType.PTR);
    run(r, t, 400.msecs);
    assert(h.sent.length == at + 1 && h.has(at, owners[1], DNSType.PTR));
    at = query(r, h, link_a, t, owners[1], DNSType.PTR);
    run(r, t, 200.msecs);
    assert(h.sent.length == at, "B remains limited after A's second expires");
    run(r, t, 600.msecs);
    query(r, h, link_a, t, owners[1], DNSType.PTR);
    run(r, t, 200.msecs);
    assert(h.sent.length == at + 1 && h.has(at, owners[1], DNSType.PTR));
    at = h.sent.length;
    ulong last_b = svc2.subtype_sent[1];
    assert(r.set_subtypes(svc2, ab[1 .. 2]));
    assert(last_b && svc2.subtype_sent[0] == last_b, "the surviving label keeps its send time");
    assert(h.sent.length == at + 1 && h.has(at, "_A._sub._matterc._udp.local", DNSType.PTR, DNSSection.answer, &ttl) && ttl == 0);
    assert(!h.has(at, "_B._sub._matterc._udp.local", DNSType.PTR));
    run(r, t, 2500.msecs);

    MDNSAdvert* pub3 = r.open(link_a, &h.event);
    assert(r.add_host(pub3, "victim", addrs[], 120.seconds) && r.publish(pub3));
    run(r, t, 1500.msecs);
    h.seen.clear();
    h.close_on_conflict = true;
    respond(r, link_a, t, "victim.local", IPv6AddrLit!"fe80::66", InetAddress(IPv6AddrLit!"fe80::66", mdns_port, 0, link_a.scope_id));
    run(r, t, 100.msecs);
    assert(h.seen.length == 1 && h.seen[0].event == MDNSEvent.conflict && !h.close_on_conflict, "a advert may close itself from its handler");
    h.seen.clear();

    MDNSHost* tie = r.add_host(pub2, "tie", addrs[], 120.seconds);
    assert(tie && r.publish(pub2));
    {
        ubyte[512] buffer;
        ubyte[max_name] owner;
        DNSWriter w = DNSWriter(buffer[], 0, 0);
        w.question(wire("tie.local", owner), DNSType.ANY, DNSClass.IN | 0x8000);
        size_t rec = w.record(wire("tie.local", owner), DNSType.AAAA, DNSClass.IN, 120);
        ubyte[16] b = address_bytes(IPv6AddrLit!"fe80::ff");
        w.bytes(b[]);
        w.end_record(DNSSection.authority, rec);
        r.receive(w.message(), InetAddress(IPv6AddrLit!"fe80::ff", mdns_port, 0, link_a.scope_id), InetAddress(mdns_address, mdns_port, 0, link_a.scope_id), link_a, t);
        rec = w.record(wire("tie.local", owner), DNSType.TXT, DNSClass.IN, 120);
        ubyte[max_rdata + 1] large_txt;
        w.bytes(large_txt[]);
        w.end_record(DNSSection.authority, rec);
        assert(!peer_wins(w.message(), &tie.item), "TXT sorts before AAAA even when it exceeds the name buffer");
    }
    assert(pub2.probes_sent == 0 && pub2.next_probe == millis(t) + 1000, "a greater rival probe defers ours");
    run(r, t, 3500.msecs);
    assert(h.seen.length == 1 && h.seen[0].event == MDNSEvent.established);
    h.seen.clear();

    InetAddress[24] many;
    foreach (i, ref a; many)
    {
        a = InetAddress(IPv6AddrLit!"fe80::1", 0);
        a._a.ipv6.addr.s[7] = cast(ushort)(i + 1);
    }
    MDNSHost* bulk;
    foreach (i; 0 .. 4)
    {
        char[5] name = "bulk0";
        name[4] += i;
        bulk = r.add_host(pub2, name[], many[], 120.seconds);
        assert(bulk);
    }
    at = h.sent.length;
    assert(r.publish(pub2));
    run(r, t, 1500.msecs);
    assert(h.seen.length == 1 && h.seen[0].event == MDNSEvent.established);
    h.seen.clear();
    size_t probes, answers;
    foreach (i; at .. h.sent.length)
    {
        DNSReader rd;
        assert(rd.open(h.sent[i].message[]));
        if (rd.flags & DNSFlags.QR)
        {
            assert(rd.validate() == rd.message.length);
            assert(rd.count[DNSSection.answer] % many.length == 0, "keep each host together");
            answers += rd.count[DNSSection.answer];
            continue;
        }
        ++probes;
        DNSReader records = rd;
        records.skip_questions();
        foreach (q; 0 .. rd.count[DNSSection.question])
        {
            DNSQuestion question;
            rd.question(question);
            ubyte[max_name] name;
            const(ubyte)[] asked = name[0 .. name_at(rd.message, question.name, name[])];
            DNSReader scan = records;
            size_t found;
            while (scan.more())
            {
                DNSRecord rec;
                scan.record(rec);
                found += name_equal(scan.message, rec.name, asked);
            }
            assert(found == many.length);
        }
        assert(rd.count[DNSSection.authority] == rd.count[DNSSection.question] * many.length);
    }
    assert(answers == 4 * many.length, "split announcements count each address once");
    assert(probes > probe_count && probes % probe_count == 0);
    h.fail_next_answer = true;
    run(r, t, 600.msecs);
    assert(!h.fail_next_answer);
    at = query(r, h, link_a, t, "bulk0.local", DNSType.AAAA);
    assert(h.sent.length == at + 1, "retry a failed packet of a split announcement");
    at = query(r, h, link_a, t, "bulk3.local", DNSType.AAAA);
    assert(h.sent.length == at, "a successful packet of the same announcement counts");

    assert(r.add_host(pub2, "five", many[0 .. 5], 120.seconds) && r.publish(pub2));
    run(r, t, 4000.msecs);
    h.seen.clear();
    at = query(r, h, link_a, t, "five.local", DNSType.AAAA);
    assert(h.sent.length == at + 1);
    run(r, t, 500.msecs);
    {
        ubyte[512] buffer;
        ubyte[max_name] owner;
        DNSWriter w = DNSWriter(buffer[], 0, 0);
        w.question(wire("five.local", owner), DNSType.ANY, DNSClass.IN);
        size_t rec = w.record(wire("five.local", owner), DNSType.AAAA, DNSClass.IN, 120);
        ubyte[16] claimed = address_bytes(IPv6AddrLit!"fe80::ff");
        w.bytes(claimed[]);
        w.end_record(DNSSection.authority, rec);
        r.receive(w.message(), InetAddress(IPv6AddrLit!"fe80::ff", mdns_port, 0, link_a.scope_id), InetAddress(mdns_address, mdns_port, 0, link_a.scope_id), link_a, t);
    }
    assert(h.sent.length == at + 2 && h.sent[at + 1].dst == h.sent[at].dst, "a probe is answered inside the rate limit");
    run(r, t, 600.msecs);
    at = query(r, h, link_a, t, "five.local", DNSType.AAAA);
    run(r, t, 200.msecs);
    assert(h.sent.length == at, "a host is never multicast without some of its addresses");

    assert(r.add_service(pub2, "full", "_large._tcp", bulk, 1, huge[0 .. 1100], null, 120.seconds));
    assert(r.publish(pub2));
    run(r, t, 3500.msecs);
    h.seen.clear();
    at = query(r, h, link_a, t, "_large._tcp.local", DNSType.PTR);
    run(r, t, 200.msecs);
    assert(h.sent.length == at + 1 && h.has(at, "bulk3.local", DNSType.AAAA, DNSSection.additional));
    assert(!h.has(at, "full._large._tcp.local", DNSType.TXT, DNSSection.additional));
    at = query(r, h, link_a, t, "full._large._tcp.local", DNSType.TXT);
    assert(h.sent.length == at + 1 && h.has(at, "full._large._tcp.local", DNSType.TXT), "an omitted additional does not count");

    MDNSService* bloated = r.add_service(pub2, "huge", "_srpl._tcp", host2, 1, huge[], null, 120.seconds);
    assert(bloated);
    at = h.sent.length;
    assert(r.publish(pub2));
    run(r, t, 100.msecs);
    assert(h.sent.length == at && h.seen.length == 1 && h.seen[0].event == MDNSEvent.failed);
    h.seen.clear();
    assert(r.add_host(pub2, "mute", addrs[], 120.seconds));
    h.failing = true;
    assert(r.publish(pub2));
    run(r, t, 1500.msecs);
    h.failing = false;
    assert(!h.seen.length);
    run(r, t, 3000.msecs);
    assert(h.seen.length == 1 && h.seen[0].event == MDNSEvent.established);
    h.seen.clear();

    InetAddress[2] pair = [ InetAddress(IPv6AddrLit!"fe80::a1", 0), InetAddress(IPv6AddrLit!"fe80::a2", 0) ];
    InetAddress[2] swapped = [ InetAddress(IPv6AddrLit!"fe80::a1", 0), InetAddress(IPv6AddrLit!"fe80::a3", 0) ];
    MDNSHost* dual = r.add_host(pub2, "dual", pair[], 120.seconds);
    assert(!r.update_host(dual, swapped[], 120.seconds), "only an established host updates");
    assert(r.publish(pub2));
    run(r, t, 4000.msecs);
    h.seen.clear();
    at = h.sent.length;
    assert(r.update_host(dual, swapped[], 120.seconds));
    run(r, t, 3000.msecs);
    assert(h.sent.length > at, "address change must announce");
    bool goodbye, announced;
    foreach (i; at .. h.sent.length)
    {
        DNSReader rd;
        assert(rd.open(h.sent[i].message[]) && rd.skip_questions());
        bool kept, flushing;
        ubyte[max_name] name;
        while (rd.more())
        {
            DNSRecord rec;
            rd.record(rec);
            if (rec.type != DNSType.AAAA || !name_equal(rd.message, rec.name, wire("dual.local", name)))
                continue;
            const(ubyte)[] data = rd.message[rec.data .. rec.data + rec.length];
            if (rec.ttl == 0)
            {
                assert(!rec.flush && data == address_bytes(pair[1]._a.ipv6.addr)[]);
                goodbye = true;
                continue;
            }
            flushing |= rec.flush;
            kept |= data == address_bytes(pair[0]._a.ipv6.addr)[];
            announced |= data == address_bytes(swapped[1]._a.ipv6.addr)[];
        }
        assert(!flushing || kept);
    }
    assert(!goodbye && announced, "the flushing announcement replaces a changed address");

    at = h.sent.length;
    assert(r.update_host(dual, swapped[], 60.seconds));
    run(r, t, 200.msecs);
    assert(h.sent.length > at && h.has(at, "dual.local", DNSType.AAAA, DNSSection.answer, &ttl) && ttl == 60);
    run(r, t, 2000.msecs);
    at = h.sent.length;
    assert(r.update_host(dual, null, 60.seconds));
    assert(h.sent.length == at + 1 && h.has(at, "dual.local", DNSType.AAAA, DNSSection.answer, &ttl) && ttl == 0, "a host left without addresses says goodbye");
    run(r, t, 2000.msecs);
    assert(h.sent.length == at + 1);

    t = MonoTime((2L << 32).msecs.ticks);
    r.addresses_changed(t);
    assert(r.scheduled && r.armed == 0 && h.armed == t, "zero is a valid deadline after wrap");
    run(r, t, 50.msecs);

    Link link_c = Collection!Link().create("mdns-test-c");
    MDNSAdvert* on_b = r.open(link_b, &h.event);
    MDNSAdvert* on_c = r.open(link_c, &h.event);
    assert(on_b && on_c && h.joined.length == 3 && h.joined[2] is link_c);
    r.close(on_c);
    assert(h.left.length == 1 && h.left[0] is link_c);
    on_c = r.open(link_c, &h.event);
    assert(h.joined.length == 4 && h.joined[3] is link_c);
    uint zone_c = link_c.scope_id;
    link_c.destroy();
    Link link_c2 = Collection!Link().create("mdns-test-c");
    assert(link_c2.scope_id == zone_c);
    MDNSAdvert* on_c2 = r.open(link_c2, &h.event);
    assert(on_c2 && h.joined.length == 5 && h.joined[4] is link_c2);
    r.close(on_c);
    assert(h.left.length == 2);
    r.close(on_c2);
    assert(h.left.length == 3 && h.left[2] is link_c2);
    link_c2.destroy();
    r.close(on_b);
    assert(h.left.length == 4 && h.left[3] is link_b);

    Link link_d = Collection!Link().create("mdns-test-d");
    MDNSAdvert* on_d = r.open(link_d, &h.event);
    assert(r.add_host(on_d, "stranded", addrs[], 120.seconds) && r.publish(on_d));
    foreach (_; 0 .. probe_count)
    {
        t = h.armed;
        r.tick(t);
    }
    assert(on_d.probes_sent == probe_count && !h.seen.length);
    link_d.destroy();
    link_d = Collection!Link().create("mdns-test-d");
    at = h.sent.length;
    run(r, t, 50.msecs);
    assert(h.seen.length == 1 && h.seen[0].event == MDNSEvent.failed && h.seen[0].pub is on_d);
    foreach (i; at .. h.sent.length)
        assert(h.sent[i].link is link_a);
    h.seen.clear();
    r.close(on_d);
    assert(h.left.length == 5, "the replacement was never joined");
    link_d.destroy();

    Link link_e = Collection!Link().create("mdns-test-e");
    static struct Handler
    {
        Responder* responder;
        BaseInterface link;
        const(InetAddress)[] addresses;
        MDNSHost* current;
        MDNSAdvert* reopened;
        uint calls;

        void event(MDNSAdvert* p, MDNSEvent result, MDNSHost*, MDNSService*) nothrow @nogc
        {
            ++calls;
            if (calls == 3)
            {
                assert(result == MDNSEvent.failed);
                responder.close(p);
                reopened = responder.open(link, &this.event);
                current = responder.add_host(reopened, "moved", addresses, 120.seconds);
                assert(current && responder.publish(reopened));
                return;
            }
            assert(result == MDNSEvent.established && current.item.state == ItemState.live);
            if (calls == 4)
                return;
            responder.remove(&current.item);
            current = responder.add_host(p, "next", addresses, 120.seconds);
            assert(current && responder.publish(p));
            if (calls == 2)
            {
                responder.cancel(p);
                ubyte[1500] large;
                assert(responder.add_service(p, "large", "_matter._tcp", null, 5540, large[], null, 120.seconds));
                assert(responder.publish(p));
            }
        }
    }
    Handler handler = Handler(&r, link_a, addrs[]);
    MDNSAdvert* mover = r.open(link_e, &handler.event);
    handler.current = r.add_host(mover, "mover", addrs[], 120.seconds);
    assert(handler.current && r.publish(mover));
    run(r, t, 4000.msecs);
    assert(handler.calls == 4 && handler.reopened.link.object is link_a);
    at = query(r, h, link_a, t, "moved.local", DNSType.AAAA, 40_000);
    assert(h.sent.length == at + 1 && h.has(at, "moved.local", DNSType.AAAA));
    r.close(handler.reopened);
    link_e.destroy();

    r.close(pub2);
    r.close(pub);
    assert(!r.links && !r.adverts);

    {
        MonoTime time = t;
        Harness both4 = create_harness("mdns-v4", time);
        scope(exit) free(both4);
        Responder v4 = Responder(both4);
        IPAddress own4 = Collection!IPAddress().create("mdns-test-own4");
        own4.address = IPNetworkAddress(IPAddrLit!"192.168.7.2", 24);
        own4.iface = link_a;
        static immutable ubyte[4] first = [ 192, 168, 7, 2 ], second = [ 192, 168, 7, 3 ], remote = [ 10, 1, 2, 3 ];
        InetAddress group4 = InetAddress(mdns_address4, mdns_port);
        InetAddress group6 = InetAddress(mdns_address, mdns_port, 0, link_a.scope_id);

        size_t ask(InetAddress from, InetAddress to, bool qu = false, DNSType type = DNSType.A)
        {
            ubyte[512] buffer;
            ubyte[max_name] owner;
            DNSWriter w = DNSWriter(buffer[], 77, 0);
            w.question(wire("OpenWatt.local", owner), type, cast(ushort)(DNSClass.IN | (qu ? 0x8000 : 0)));
            size_t before = both4.sent.length;
            v4.receive(w.message(), from, to, link_a, time);
            return before;
        }

        InetAddress[2] both = [ InetAddress(IPAddrLit!"10.1.2.3", 0), InetAddress(IPv6AddrLit!"fd00::3", 0) ];
        MDNSAdvert* p = v4.open(link_a, &both4.event);
        assert(v4.add_service(p, "lamp", "_matter._tcp", null, 5540, null, null, 120.seconds));
        assert(v4.add_host(p, "bridged", both[], 120.seconds));
        assert(v4.publish(p));
        run(v4, time, 3.seconds);
        assert(both4.seen.length == 1 && both4.seen[0].event == MDNSEvent.established);
        assert(both4.joined4.length == 1 && both4.joined4[0] == IPAddrLit!"192.168.7.2");
        assert(both4.sent.length >= 8 && !(both4.sent.length & 1));
        for (size_t i = 0; i < both4.sent.length; i += 2)
            assert(both4.sent[i].dst == group6 && both4.sent[i + 1].dst == group4 && both4.sent[i].message[] == both4.sent[i + 1].message[]);
        size_t last = both4.sent.length - 1;
        assert(both4.has(last, "bridged.local", DNSType.A, DNSSection.answer, null, null, remote[]) && both4.has(last, "bridged.local", DNSType.AAAA));

        run(v4, time, 2.seconds);
        InetAddress neighbour = InetAddress(IPAddrLit!"192.168.7.9", mdns_port);
        size_t from = ask(neighbour, group4);
        assert(both4.sent.length == from + 2 && both4.has(from + 1, "OpenWatt.local", DNSType.A, DNSSection.answer, null, null, first[]));
        from = ask(neighbour, group4, true);
        assert(both4.sent.length == from + 1 && both4.sent[from].dst == neighbour, "a neighbour that asks for unicast gets it");
        InetAddress self4 = InetAddress(IPAddrLit!"192.168.7.2", mdns_port);
        InetAddress outside = InetAddress(IPAddrLit!"8.8.8.8", mdns_port);
        ask(neighbour, self4);
        run(v4, time, 200.msecs);
        size_t direct = both4.sent.length;
        ask(outside, self4, true);
        run(v4, time, 200.msecs);
        assert(both4.sent.length == direct, "a direct query from off the link is dropped");
        ask(neighbour, InetAddress(IPAddrLit!"224.0.0.1", mdns_port), true);
        assert(both4.sent.length == direct, "another group is not ours");

        both4.sent.clear();
        uint before_change = address_generation;
        own4.address = IPNetworkAddress(IPAddrLit!"192.168.7.3", 24);
        assert(address_generation != before_change);
        v4.addresses_changed(time);
        run(v4, time, 3.seconds);
        assert(both4.left4.length == 1 && both4.left4[0] == IPAddrLit!"192.168.7.2");
        assert(both4.joined4.length == 2 && both4.joined4[1] == IPAddrLit!"192.168.7.3");
        assert(both4.count(false, false) == 2 * probe_count, "names are probed again after an address change");
        assert(both4.has(both4.sent.length - 1, "OpenWatt.local", DNSType.A, DNSSection.answer, null, null, second[]));

        foreach (refuse4; [ true, false ])
        {
            both4.sent.clear();
            both4.seen.clear();
            both4.refuse4 = refuse4;
            both4.refuse6 = !refuse4;
            Responder half = Responder(both4);
            MDNSAdvert* one = half.open(link_a, &both4.event);
            assert(half.add_host(one, "half", both[], 120.seconds) && half.publish(one));
            run(half, time, 3.seconds);
            assert(both4.seen.length == 1 && both4.seen[0].event == MDNSEvent.established, "one family is enough");
            foreach (ref m; both4.sent)
                assert(m.dst == (refuse4 ? group6 : group4), "nothing is sent where the group was not joined");
            both4.refuse4 = both4.refuse6 = false;
            both4.sent.clear();
            both4.left.clear();
            both4.left4.clear();
            InetAddress late = refuse4 ? group4 : group6, working = refuse4 ? group6 : group4;
            for (uint waited; !both4.sent.length; ++waited)
            {
                assert(waited < 700);
                run(half, time, 50.msecs);
            }
            ubyte[512] buffer;
            ubyte[max_name] owner;
            DNSWriter question = DNSWriter(buffer[], 0, 0);
            question.question(wire("half.local", owner), DNSType.A, DNSClass.IN);
            half.receive(question.message(), InetAddress(IPv6AddrLit!"fe80::9", mdns_port), working, link_a, time);
            assert(both4.sent.length == 2 && both4.sent[1].dst == working && both4.has(1, "half.local", DNSType.A), "it goes on answering where it was");
            half.receive(question.message(), neighbour, late, link_a, time);
            run(half, time, 600.msecs);
            assert(both4.sent.length == 1 + probe_count);
            run(half, time, 2.seconds);
            assert(!both4.left.length && !both4.left4.length && !both4.count(true, true), "nothing is withdrawn");
            size_t probed;
            foreach (ref m; both4.sent[])
            {
                bool probe = (m.message[2] & 0x80) == 0;
                assert(!probe || m.dst == late);
                assert(probe || m.dst == working || probed == probe_count, "it answers only once the names are checked");
                probed += probe;
            }
            assert(probed == probe_count && both4.has(both4.sent.length - 2, "half.local", DNSType.A) && both4.has(both4.sent.length - 1, "half.local", DNSType.A));
            assert(both4.sent[$ - 2].dst == group6 && both4.sent[$ - 1].dst == group4, "the missing group is joined later");
            half.close(one);
            half.stop();
        }

        version (UseInternalIPStack) {} else
        {
            both4.sent.clear();
            both4.seen.clear();
            Responder sender = Responder(both4);
            MDNSAdvert* one = sender.open(link_a, &both4.event);
            MDNSService* lamp = sender.add_service(one, "echo", "_matter._tcp", sender.add_host(one, "half", both[], 120.seconds), 5540, null, null, 120.seconds);
            assert(sender.publish(one));
            for (uint waited; !both4.seen.length; ++waited)
            {
                assert(waited < 100);
                run(sender, time, 50.msecs);
            }
            run(sender, time, 50.msecs);
            size_t latest = both4.sent.length - 1;
            assert(both4.has(latest, "echo._matter._tcp.local", DNSType.SRV) && both4.sent[latest].dst == group4 && both4.sent[latest - 1].dst == group6);
            assert(sender.update_service(lamp, 5541, null, 120.seconds));
            both4.seen.clear();
            InetAddress self6 = InetAddress(IPv6AddrLit!"fe80::1", mdns_port);
            sender.receive(both4.sent[latest].message[], self6, group6, link_a, time);
            sender.receive(both4.sent[latest].message[], self4, group4, link_a, time);
            run(sender, time, 50.msecs);
            assert(!both4.seen.length, "each family echoes the same packet");
            sender.receive(both4.sent[latest].message[], self4, group4, link_a, time);
            run(sender, time, 50.msecs);
            assert(both4.seen.length == 1 && both4.seen[0].event == MDNSEvent.conflict);
            sender.close(one);
            sender.stop();
        }

        Collection!IPAddress().remove(own4);
        free(own4);
        v4.addresses_changed(time);
        run(v4, time, 1.seconds);
        both4.sent.clear();
        run(v4, time, 3.seconds);
        foreach (ref m; both4.sent)
            assert(m.dst.family == AddressFamily.ipv6);
        v4.close(p);
        assert(!v4.links && !v4.adverts);
    }

    // another device claims the same name while it is being checked on the IP version that joined late
    foreach (ubyte bid; [ 1, 200 ])
    {
        MonoTime time = t;
        Harness both_ways = create_harness("mdns-tie", time);
        scope(exit) free(both_ways);
        IPAddress here = Collection!IPAddress().create("mdns-test-tie");
        here.address = IPNetworkAddress(IPAddrLit!"192.168.7.2", 24);
        here.iface = link_a;
        Responder claims = Responder(both_ways);
        InetAddress[1] ten = [ InetAddress(IPAddrLit!"10.1.2.3", 0) ];
        InetAddress late = InetAddress(mdns_address4, mdns_port), neighbour = InetAddress(IPAddrLit!"192.168.7.9", mdns_port);
        both_ways.refuse4 = true;
        MDNSAdvert* one = claims.open(link_a, &both_ways.event);
        assert(claims.add_host(one, "tie", ten[], 120.seconds) && claims.publish(one));
        run(claims, time, 3.seconds);
        both_ways.refuse4 = false;
        both_ways.sent.clear();
        both_ways.seen.clear();
        for (uint waited; !both_ways.sent.length; ++waited)
        {
            assert(waited < 700);
            run(claims, time, 50.msecs);
        }

        void claim(bool answer)
        {
            ubyte[512] buffer;
            ubyte[max_name] owner;
            const(ubyte)[] name = wire("tie.local", owner);
            DNSWriter w = DNSWriter(buffer[], 0, answer ? DNSFlags.QR | DNSFlags.AA : 0);
            if (!answer)
                w.question(name, DNSType.ANY, DNSClass.IN);
            size_t start = w.record(name, DNSType.A, DNSClass.IN, 120);
            ubyte[4] address = [ 10, 1, 2, bid ];
            w.bytes(address[]);
            w.end_record(answer ? DNSSection.answer : DNSSection.authority, start);
            claims.receive(w.message(), neighbour, late, link_a, time);
        }
        size_t announced_late()
        {
            size_t n;
            foreach (ref m; both_ways.sent[])
                n += m.dst == late && (m.message[2] & 0x80);
            return n;
        }
        claim(false);
        run(claims, time, 900.msecs);
        assert(announced_late() == (bid < 3), "the larger address wins");
        size_t asked = query(claims, both_ways, link_a, time, "tie.local", DNSType.A);
        if (bid > 3)
        {
            assert(both_ways.sent.length == asked + 1 && both_ways.sent[asked].dst.family == AddressFamily.ipv6, "still answered where it was");
            run(claims, time, 200.msecs);
            assert(both_ways.sent[$ - 1].dst == late && !(both_ways.sent[$ - 1].message[2] & 0x80), "asks again after a second");
            claim(true);
            run(claims, time, 2.seconds);
            assert(!announced_late() && both_ways.seen.length == 1 && both_ways.seen[0].event == MDNSEvent.conflict);
        }
        claims.close(one);
        Collection!IPAddress().remove(here);
        free(here);
    }
    {
        MonoTime time = t;
        Harness none = create_harness("mdns-nsec", time);
        scope(exit) free(none);
        Responder lacks = Responder(none);
        static immutable ubyte[] only_a = [ 0, 1, 0x40 ], only_aaaa = [ 0, 4, 0, 0, 0, 8 ];
        InetAddress[1] four = [ InetAddress(IPAddrLit!"10.1.2.3", 0) ], six = [ InetAddress(IPv6AddrLit!"fd00::3", 0) ];
        MDNSAdvert* hosts = lacks.open(link_a, &none.event);
        assert(lacks.add_host(hosts, "four", four[], 120.seconds) && lacks.add_host(hosts, "six", six[], 120.seconds));
        assert(lacks.add_service(hosts, "lamp", "_matter._tcp", null, 5540, null, null, 120.seconds) && lacks.publish(hosts));
        run(lacks, time, 5.seconds);

        // the record of one type that packet `reply` carries for `name`
        bool find(size_t reply, const(char)[] name, DNSType type, out DNSRecord found)
        {
            ubyte[max_name] owner;
            const(ubyte)[] wanted = wire(name, owner);
            DNSReader rd;
            assert(rd.open(none.sent[reply].message[]) && rd.skip_questions());
            while (rd.more())
            {
                rd.record(found);
                if (found.type == type && name_equal(rd.message, found.name, wanted))
                    return true;
            }
            return false;
        }
        bool lists(size_t reply, const(char)[] name, const(ubyte)[] map)
        {
            DNSRecord rec;
            if (!find(reply, name, DNSType.NSEC, rec))
                return false;
            const(ubyte)[] data = none.sent[reply].message[][rec.data .. rec.data + rec.length];
            return rec.flush && rec.ttl == 120 && data.length == 2 + map.length && data[2 .. $] == map;
        }
        DNSRecord rec;
        size_t reply = query(lacks, none, link_a, time, "four.local", DNSType.A);
        assert(none.sent.length == reply + 1 && find(reply, "four.local", DNSType.A, rec) && rec.section == DNSSection.answer && lists(reply, "four.local", only_a));
        run(lacks, time, 1100.msecs);
        none.sent.clear();
        reply = query(lacks, none, link_a, time, "four.local", DNSType.AAAA);
        assert(none.sent.length == reply + 1 && lists(reply, "four.local", only_a) && find(reply, "four.local", DNSType.NSEC, rec) && rec.section == DNSSection.answer);
        assert(find(reply, "four.local", DNSType.A, rec) && rec.section == DNSSection.additional);
        Array!ubyte denial = none.sent[reply].message;
        reply = query(lacks, none, link_a, time, "four.local", DNSType.AAAA);
        assert(none.sent.length == reply, "said a moment ago");
        run(lacks, time, 1100.msecs);
        reply = query(lacks, none, link_a, time, "six.local", DNSType.A);
        assert(none.sent.length == reply + 1 && lists(reply, "six.local", only_aaaa));
        reply = query(lacks, none, link_a, time, "OpenWatt.local", DNSType.HTTPS);
        version (UseInternalIPStack) {} else
            assert(none.sent.length == reply, "the host system may publish more for this name");

        // a one-shot asker gets an ordinary reply without answers
        reply = query(lacks, none, link_a, time, "four.local", DNSType.AAAA, 40000);
        assert(none.sent.length == reply + 1 && none.sent[reply].dst.port == 40000);
        static immutable ubyte[] nothing = cast(immutable(ubyte)[])"\x00\x4D\x84\x00\x00\x01\x00\x00\x00\x00\x00\x00\x04four\x05local\x00\x00\x1C\x00\x01";
        assert(none.sent[reply].message[] == nothing);
        reply = query(lacks, none, link_a, time, "four.local", DNSType.A, 40000);
        assert(none.sent.length == reply + 1 && find(reply, "four.local", DNSType.A, rec) && !find(reply, "four.local", DNSType.NSEC, rec));
        reply = query(lacks, none, link_a, time, "five.local", DNSType.AAAA, 40000);
        assert(none.sent.length == reply, "not our name");

        // an address that went out a moment ago, or that the asker lists, does not silence the denial
        run(lacks, time, 1100.msecs);
        for (Item* it = lacks.links.items; it; it = it.next)
            it.sent[0] = time.ticks;
        reply = query(lacks, none, link_a, time, "four.local", DNSType.AAAA);
        assert(none.sent.length == reply + 1 && lists(reply, "four.local", only_a) && !find(reply, "four.local", DNSType.A, rec));
        foreach (listed; [ DNSType.A, DNSType.NSEC ])
        {
            run(lacks, time, 1100.msecs);
            ubyte[512] buffer;
            ubyte[max_name] owner;
            const(ubyte)[] name = wire("four.local", owner);
            DNSWriter w = DNSWriter(buffer[], 0, 0);
            w.question(name, DNSType.AAAA, DNSClass.IN);
            size_t start = w.record(name, listed, DNSClass.IN, 120);
            if (listed == DNSType.NSEC)
                w.put_name(name);
            static immutable ubyte[4] address = [ 10, 1, 2, 3 ];
            w.bytes(listed == DNSType.A ? address[] : only_a);
            w.end_record(DNSSection.answer, start);
            reply = none.sent.length;
            lacks.receive(w.message(), InetAddress(IPv6AddrLit!"fe80::99", mdns_port, 0, link_a.scope_id), InetAddress(mdns_address, mdns_port, 0, link_a.scope_id), link_a, time);
            assert(none.sent.length == reply + (listed == DNSType.A), "only a listed NSEC does");
        }

        ubyte[max_name] whom;
        InetAddress neighbour = InetAddress(IPv6AddrLit!"fe80::9", mdns_port, 0, link_a.scope_id), everyone = InetAddress(mdns_address, mdns_port, 0, link_a.scope_id);
        Listener absent, watching;
        assert(lacks.request(wire("four.local", whom), DNSType.AAAA, link_a, 3.seconds, &absent.result));
        auto watcher = lacks.request(wire("four.local", whom), DNSType.AAAA, link_a, Duration(), &watching.result);
        lacks.receive(denial[], neighbour, everyone, link_a, time);
        lacks.tick(time);
        assert(absent.finished == 1 && !absent.records && !watching.finished, "a denial ends a lookup but not a watch");
        lacks.cancel(watcher);

        // maps that are empty, too long, cut short or for another window say nothing
        static immutable ubyte[16] zeros;
        foreach (map; [ zeros[0 .. 2], only_a[0 .. 2], cast(immutable(ubyte)[])"\x00\x21\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00", cast(immutable(ubyte)[])"\x01\x01\x40" ])
        {
            ubyte[512] buffer;
            const(ubyte)[] name = wire("lone.local", whom);
            DNSWriter w = DNSWriter(buffer[], 0, DNSFlags.QR | DNSFlags.AA);
            size_t start = w.record(name, DNSType.NSEC, DNSClass.IN | 0x8000, 120);
            w.put_name(name);
            w.bytes(map);
            w.end_record(DNSSection.answer, start);
            Listener waits;
            auto lookup = lacks.request(name, DNSType.AAAA, link_a, 3.seconds, &waits.result);
            lacks.receive(w.message(), neighbour, everyone, link_a, time);
            lacks.tick(time);
            assert(!waits.finished && !waits.records);
            start = w.record(name, DNSType.AAAA, DNSClass.IN | 0x8000, 120);
            w.bytes(zeros[0 .. 16]);
            w.end_record(DNSSection.answer, start);
            lacks.receive(w.message(), neighbour, everyone, link_a, time);
            assert(waits.records == 1, "the address beside it still counts");
            lacks.cancel(lookup);
        }
        lacks.close(hosts);
    }
    {
        MonoTime time = t;
        Harness served = create_harness("mdns-service", time);
        scope(exit) free(served);
        auto services = Collection!MDNSEntry();
        MDNSEntry web = services.create("web");
        assert(web.service_type(StringLit!"_http"));
        assert(!web.service_type(StringLit!"_http._tcp"));
        const(char)[][2] pairs = [ "path=/", "v=1" ];
        assert(!web.txt(pairs[]) && web.txt.length == 2 && web.txt[1] == "v=1");
        services.update_all();
        assert(!web.running && !mdns.links, "nothing to announce without an interface and port");
        web.port = 80;
        assert(!web.iface(link_a));
        services.update_all();
        assert(mdns.links && !web.running, "waits for a server");

        mdns.start(served);
        scope(exit) mdns.stop();
        void settle(Duration span)
        {
            run(mdns, time, span);
            services.update_all();
        }
        settle(500.msecs);
        assert(!web.running);
        run(mdns, time, 2.seconds);
        assert(mdns.settled(web._advert) && !web.running);
        mdns.stop();
        services.update_all();
        assert(!web.running, "the server went before the entry heard that its name was free");
        mdns.start(served);
        settle(50.msecs);
        assert(!web.running);
        settle(3.seconds);
        assert(web.running);
        Table table;
        mdns.list(table);
        assert(table.num_rows == 2);
        size_t last = served.sent.length - 1;
        assert(served.has(last, "OpenWatt._http._tcp.local", DNSType.TXT, DNSSection.answer, null, null, cast(const(ubyte)[])"\x06path=/\x03v=1"));
        assert(served.has(last, "OpenWatt._http._tcp.local", DNSType.SRV) && served.has(last, "_http._tcp.local", DNSType.PTR));

        InetAddress rival6 = InetAddress(IPv6AddrLit!"fe80::77", mdns_port, 0, link_a.scope_id);
        void claim()
        {
            ubyte[512] buffer;
            ubyte[max_name] owner, target;
            DNSWriter w = DNSWriter(buffer[], 0, DNSFlags.QR | DNSFlags.AA);
            size_t rec = w.record(wire("OpenWatt._http._tcp.local", owner), DNSType.SRV, DNSClass.IN | 0x8000, 120);
            w.bytes(cast(const(ubyte)[])"\x00\x00\x00\x00\x27\x0F");
            w.put_name(wire("other.local", target));
            w.end_record(DNSSection.answer, rec);
            mdns.receive(w.message(), rival6, InetAddress(mdns_address, mdns_port, 0, link_a.scope_id), link_a, time);
        }
        for (size_t i = 0; i < 20 && web.status_message() != "this name is already in use"; ++i)
        {
            claim();
            settle(100.msecs);
        }
        assert(!web.running && web.status_message() == "this name is already in use");

        assert(!web.instance(StringLit!"Other"));
        foreach (i; 0 .. 4)
            settle(1.seconds);
        assert(web.running);
        served.sent.clear();
        web.destroy();
        uint left = 9;
        assert(served.sent.length == 1 && served.has(0, "Other._http._tcp.local", DNSType.SRV, DNSSection.answer, &left) && left == 0);
        assert(!mdns.links && !mdns.adverts);
        services.update_all();
    }
}

version (unittest) version (UseInternalIPStack)
public void test_mdns_console()
{
    import manager.console.session : StringSession;
    import manager.expression : NamedArgument;
    import router.iface.ethernet : EthernetStation;
    import router.iface.packet : Packet, packet_free;
    import urt.string : contains, findFirst;
    import urt.system : sleep;
    import urt.variant : Variant;

    static class Link : EthernetStation
    {
        enum type_name = "mdns-console-link";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Link, id, flags);
            _state = State.running;
            _status.link_status = LinkStatus.up;
        }
        override void medium_tx(Packet* packet) { packet_free(packet); }
        void plug(bool up) { set_link(up); }
    }

    static MutableString!0 console(const(char)[] command)
    {
        StringSession session = g_app.console.createSession!StringSession();
        scope (exit)
            g_app.console.destroy_session(session);
        Variant result;
        assert(!g_app.console.execute(session, command, result));
        return session.takeOutput();
    }

    Link link = Collection!Link().create("mdns-console");
    IPv6Address address = Collection!IPv6Address().create("mdns-console", ObjectFlags.none, NamedArgument("address", IPv6NetworkAddress(IPv6AddrLit!"fe80::5", 64)), NamedArgument("interface", cast(BaseInterface)link));
    console("/protocol/mdns/server/add name=test");
    console("/protocol/mdns/service/add name=web interface=mdns-console instance=Web service-type=_http._tcp port=8080");
    MDNSEntry web = Collection!MDNSEntry().get("web");
    MDNSServer server = Collection!MDNSServer().get("test");
    assert(web && server);

    static void step()
    {
        MDNSModule.module_state.update();
        g_app.process_due();
        MDNSModule.module_state.update();
    }
    void wait()
    {
        for (uint i; !web.running; ++i)
        {
            assert(i < 500);
            sleep(10.msecs);
            step();
        }
    }
    void lost(const(char)[] status)
    {
        step();
        assert(!web.running && console("/protocol/mdns/adverts")[].contains(status));
    }

    // a module's own service is listed, but isn't an entry to edit
    static struct Module
    {
        void event(MDNSAdvert*, MDNSEvent, MDNSHost*, MDNSService*) nothrow @nogc {}
    }
    Module owner;
    MDNSAdvert* advert = mdns.open(link, &owner.event);
    assert(mdns.add_service(advert, "Bridge", "_matter._tcp", null, 5540, null, null, 120.seconds) && mdns.publish(advert));
    wait();
    foreach (i; 0 .. 30)
    {
        sleep(10.msecs);
        step();
    }
    MutableString!0 listed = console("/protocol/mdns/adverts");
    assert(listed[].contains("Web._http._tcp.local") && listed[].contains("8080"));
    const(char)[] row = listed[];
    row = row[row.findFirst("Bridge._matter._tcp.local") .. $];
    row = row[0 .. row.findFirst('\n')];
    foreach (cell; [ "mdns-console", "announced", "5540", tconcat(system_hostname[], ".local") ])
    {
        size_t at = row.findFirst(cell);
        assert(at < row.length);
        row = row[at + cell.length .. $];
    }
    assert(!console("/protocol/mdns/service/print")[].contains("Bridge"));

    link.plug(false);
    lost("waiting");
    link.plug(true);
    lost("probing");
    wait();
    server.destroy();
    lost("waiting");
    console("/protocol/mdns/server/add name=test");
    wait();

    console("/protocol/mdns/service/remove web");
    mdns.close(advert);
    Collection!MDNSServer().get("test").destroy();
    step();
    assert(!mdns.links);
    address.destroy();
    link.destroy();
}
