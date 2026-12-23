module protocol.ip.neighbour;

version (ip_stack):
version (UseInternalIPStack):

import urt.array;
import urt.inet;
import urt.log;
import urt.time;

import router.iface;
import router.iface.packet;

private alias log = Log!"neighbour";

// TODO: replace fixed-slot pending queue with byte-budget buffer (cf. Linux unres_qlen_bytes).
private enum pending_queue_depth = 3;

nothrow @nogc:


enum NeighbourState : ubyte
{
    incomplete,     // resolution in flight (ARP request / NS sent)
    reachable,      // confirmed within reachable_time
    stale,          // unconfirmed, use but probe on next send
    failed,         // resolution gave up -> drop queued packets
}

struct Ingress
{
    BaseInterface iface;
    bool forwarded;
}

struct NeighbourEntry(IP)
{
    IP ip;
    BaseInterface iface;
    ubyte[16] link_addr;        // MAC (6) or EUI-64 (8) etc.
    MonoTime last_confirmed;
    MonoTime last_request;
    Packet*[pending_queue_depth] pending;
    ubyte link_addr_len;
    NeighbourState state;
    ubyte retry_count;
    ubyte pending_count;
    bool is_router;
    static if (is(IP == IPv6Addr))
    {
        bool managed;
        uint attempt;
        Ingress[pending_queue_depth] pending_ingress;
    }
}

struct ResolvePolicy
{
    Duration retry_interval = 1.seconds;
    ubyte max_retries = 3;
    ubyte pend_limit = pending_queue_depth;
}

// Callouts may re-enter the cache, so no entry reference is held across one.
struct NeighbourCache(IP)
{
nothrow @nogc:

    enum bool link_managed = is(IP == IPv6Addr);

    static if (link_managed)
    {
        alias SendRequestDg = bool delegate(IP target, BaseInterface iface) nothrow @nogc;
        alias UnreachableDg = void delegate(Packet* pkt, BaseInterface iface, Ingress ingress) nothrow @nogc;
        alias PolicyDg      = ResolvePolicy delegate(BaseInterface iface) nothrow @nogc;
    }
    else
        alias SendRequestDg = void delegate(IP target, BaseInterface iface) nothrow @nogc;
    alias DrainDg = void delegate(Packet* pkt, BaseInterface iface, IP ip, const(ubyte)[] link_addr) nothrow @nogc;

    enum uint  reachable_time_ms       = 30_000;
    enum uint  stale_probe_interval_ms = 5_000;
    enum ubyte max_stale_probes        = 3;
    enum uint  failed_lifetime_ms      = 60_000;

    SendRequestDg send_request;
    DrainDg       drain;
    static if (link_managed)
    {
        UnreachableDg unreachable;
        PolicyDg      policy;
    }

    void learn(IP ip, BaseInterface iface, const(ubyte)[] link_addr)
    {
        if (link_addr.length == 0 || link_addr.length > 16)
            return;

        MonoTime now = getTime();

        foreach (ref e; _entries[])
        {
            if (e.iface is iface && e.ip == ip)
            {
                if (managed(e))
                    return;
                e.link_addr[0 .. link_addr.length] = link_addr[];
                e.link_addr_len  = cast(ubyte)link_addr.length;
                e.state          = NeighbourState.reachable;
                e.last_confirmed = now;
                e.retry_count    = 0;
                drain_pending(ip, iface);
                return;
            }
        }

        NeighbourEntry!IP n;
        n.ip                       = ip;
        n.iface                    = iface;
        n.link_addr[0..link_addr.length] = link_addr[];
        n.link_addr_len            = cast(ubyte)link_addr.length;
        n.state                    = NeighbourState.reachable;
        n.last_confirmed           = now;
        _entries ~= n;
    }

    void observe(IP ip, BaseInterface iface, const(ubyte)[] link_addr)
    {
        if (link_addr.length == 0 || link_addr.length > 16)
            return;

        if (auto e = find(ip, iface))
        {
            if (managed(*e))
                return;
            bool changed = e.link_addr_len != link_addr.length || e.link_addr[0 .. e.link_addr_len] != link_addr;
            if (changed || e.state == NeighbourState.incomplete || e.state == NeighbourState.failed)
            {
                e.link_addr[0 .. link_addr.length] = link_addr[];
                e.link_addr_len = cast(ubyte)link_addr.length;
                e.state = NeighbourState.stale;
                e.retry_count = 0;
            }
            drain_pending(ip, iface);
            return;
        }

        NeighbourEntry!IP entry;
        entry.ip = ip;
        entry.iface = iface;
        entry.link_addr[0 .. link_addr.length] = link_addr[];
        entry.link_addr_len = cast(ubyte)link_addr.length;
        entry.state = NeighbourState.stale;
        entry.last_request = getTime();
        _entries ~= entry;
    }

    bool advertise(IP ip, BaseInterface iface, const(ubyte)[] link_addr, bool router, bool solicited, bool override_)
    {
        NeighbourEntry!IP* entry = find(ip, iface);
        if (!entry)
            return false;
        if (managed(*entry))
            return true;
        if (entry.state == NeighbourState.incomplete)
        {
            if (link_addr.length == 0 || link_addr.length > entry.link_addr.length)
                return false;
            entry.link_addr[0 .. link_addr.length] = link_addr[];
            entry.link_addr_len = cast(ubyte)link_addr.length;
            entry.state = solicited ? NeighbourState.reachable : NeighbourState.stale;
        }
        else if (link_addr.length)
        {
            if (link_addr.length > entry.link_addr.length)
                return false;
            bool changed = entry.link_addr_len != link_addr.length || entry.link_addr[0 .. entry.link_addr_len] != link_addr;
            if (changed && !override_)
            {
                if (entry.state == NeighbourState.reachable)
                    entry.state = NeighbourState.stale;
                entry.is_router = router;
                return true;
            }
            if (changed)
            {
                entry.link_addr[0 .. link_addr.length] = link_addr[];
                entry.link_addr_len = cast(ubyte)link_addr.length;
                entry.state = solicited ? NeighbourState.reachable : NeighbourState.stale;
            }
            else if (solicited)
                entry.state = NeighbourState.reachable;
        }
        else if (solicited)
            entry.state = NeighbourState.reachable;

        entry.is_router = router;
        entry.retry_count = 0;
        if (solicited)
            entry.last_confirmed = getTime();
        drain_pending(ip, iface);
        return true;
    }

    static if (link_managed)
    {
        void manage(IP ip, BaseInterface iface, const(ubyte)[] link_addr)
        {
            if (link_addr.length == 0 || link_addr.length > 16)
                return;
            NeighbourEntry!IP* e = find(ip, iface);
            if (!e)
            {
                NeighbourEntry!IP n;
                n.ip    = ip;
                n.iface = iface;
                _entries ~= n;
                e = &_entries[$ - 1];
            }
            e.link_addr[0 .. link_addr.length] = link_addr[];
            e.link_addr_len  = cast(ubyte)link_addr.length;
            e.state          = NeighbourState.reachable;
            e.last_confirmed = getTime();
            e.retry_count    = 0;
            e.managed        = true;
            drain_pending(ip, iface);
        }

        bool forget(IP ip, BaseInterface iface)
        {
            foreach (i, ref e; _entries[])
            {
                if (e.iface is iface && e.ip == ip)
                {
                    free_pending(e);
                    _entries.removeSwapLast(i);
                    return true;
                }
            }
            return false;
        }
    }

    void forget_interface(BaseInterface iface)
    {
        static if (link_managed)
        {
            foreach (ref e; _entries[])
                foreach (ref ingress; e.pending_ingress[0 .. e.pending_count])
                    if (ingress.iface is iface)
                        ingress.iface = null;
        }
        for (size_t i = _entries.length; i > 0; --i)
        {
            if (_entries[i - 1].iface !is iface)
                continue;
            free_pending(_entries[i - 1]);
            _entries.removeSwapLast(i - 1);
        }
    }

    NeighbourEntry!IP* find(IP ip, BaseInterface iface)
    {
        foreach (ref e; _entries[])
            if (e.iface is iface && e.ip == ip)
                return &e;
        return null;
    }

    // the link address of a reachable neighbour, or null
    const(ubyte)[] resolve(IP ip, BaseInterface iface)
    {
        if (auto e = find(ip, iface))
            if (e.state == NeighbourState.reachable || e.state == NeighbourState.stale)
                return e.link_addr[0 .. e.link_addr_len];
        return null;
    }

    void pend(IP ip, BaseInterface iface, Packet* pkt, BaseInterface ingress = null)
    {
        ResolvePolicy p = policy_for(iface);
        if (iface && iface.destroyed)
            return packet_free(pkt);
        NeighbourEntry!IP* e = find(ip, iface);
        if (e && e.state != NeighbourState.failed)
        {
            queue_pending(*e, pkt, p.pend_limit, ingress);
            if (e.state != NeighbourState.incomplete)
                drain_pending(ip, iface);
            return;
        }

        if (!e)
        {
            NeighbourEntry!IP n;
            n.ip    = ip;
            n.iface = iface;
            _entries ~= n;
            e = &_entries[$ - 1];
        }
        e.state       = NeighbourState.incomplete;
        e.retry_count = 1;
        queue_pending(*e, pkt, p.pend_limit, ingress);
        solicit(*e, getTime());
    }

    void tick(MonoTime now)
    {
        for (size_t i = 0; i < _entries.length; ++i)
        {
            NeighbourEntry!IP* e = &_entries[i];
            if (managed(*e))
                continue;
            final switch (e.state) with (NeighbourState)
            {
                case incomplete:
                    IP ip = e.ip;
                    BaseInterface iface = e.iface;
                    ResolvePolicy p = policy_for(iface);
                    static if (link_managed)
                    {
                        e = find(ip, iface);
                        if (!e || e.state != incomplete)
                            break;
                    }
                    if (now - e.last_request < p.retry_interval)
                        break;
                    if (e.retry_count >= p.max_retries)
                    {
                        e.state = NeighbourState.failed;
                        e.last_confirmed = now;     // repurposed as failure timestamp
                        free_pending(*e);
                        break;
                    }
                    ++e.retry_count;
                    solicit(*e, now);
                    break;

                case reachable:
                    if (now - e.last_confirmed >= reachable_time_ms.msecs)
                    {
                        e.state        = NeighbourState.stale;
                        e.last_request = now;       // arm probe interval
                        e.retry_count  = 0;
                    }
                    break;

                case stale:
                    if (now - e.last_request < stale_probe_interval_ms.msecs)
                        break;
                    if (e.retry_count >= max_stale_probes)
                    {
                        e.state          = NeighbourState.failed;
                        e.last_confirmed = now;
                        break;
                    }
                    ++e.retry_count;
                    e.last_request = now;
                    if (send_request)
                        send_request(e.ip, e.iface);
                    break;

                case failed:
                    break;
            }
        }

        // GC failed entries past their lifetime; iterate in reverse for swap-remove safety
        for (size_t i = _entries.length; i > 0; --i)
        {
            size_t idx = i - 1;
            auto e = &_entries[idx];
            if (e.state == NeighbourState.failed
                && now - e.last_confirmed >= failed_lifetime_ms.msecs)
            {
                free_pending(*e);
                _entries.removeSwapLast(idx);
            }
        }
    }

    auto entries() inout pure
        => _entries[];

private:
    static bool managed(ref const NeighbourEntry!IP e)
    {
        static if (link_managed)
            return e.managed;
        else
            return false;
    }

    ResolvePolicy policy_for(BaseInterface iface)
    {
        static if (link_managed)
            return policy ? policy(iface) : ResolvePolicy();
        else
            return ResolvePolicy();
    }

    void solicit(ref NeighbourEntry!IP e, MonoTime now)
    {
        e.last_request = now;
        if (!send_request)
            return;
        static if (link_managed)
        {
            uint attempt = ++_attempt;
            e.attempt = attempt;
            IP ip = e.ip;
            BaseInterface iface = e.iface;
            if (send_request(ip, iface))
                return;
            NeighbourEntry!IP* refused = find(ip, iface);
            if (refused && refused.state == NeighbourState.incomplete && refused.attempt == attempt)
                fail(*refused, now);
        }
        else
            send_request(e.ip, e.iface);
    }

    static if (link_managed)
    {
        void fail(ref NeighbourEntry!IP e, MonoTime now)
        {
            e.state = NeighbourState.failed;
            e.last_confirmed = now;
            if (!unreachable)
                return free_pending(e);
            IP ip = e.ip;
            BaseInterface iface = e.iface;
            NeighbourEntry!IP* waiting = &e;
            while (waiting && waiting.state == NeighbourState.failed && waiting.pending_count)
            {
                Ingress ingress = waiting.pending_ingress[0];
                unreachable(take_pending(*waiting), iface, ingress);
                waiting = find(ip, iface);
            }
        }
    }

    void queue_pending(ref NeighbourEntry!IP e, Packet* pkt, ubyte limit, BaseInterface ingress)
    {
        if (limit == 0 || limit > pending_queue_depth)
            limit = pending_queue_depth;
        if (e.pending_count >= limit)
        {
            // evict oldest to make room for newest
            packet_free(take_pending(e));

            ++_pending_overflow;
            if (_pending_overflow == 1 || (_pending_overflow & 0xFF) == 0)
                log.warning("pending-queue overflow #", _pending_overflow,
                            ": dropping queued packet for ", e.ip,
                            " on ", e.iface.name, " (state=", e.state, ")");
        }
        Packet* queued = packet_keep(pkt);
        if (!queued)
            return;
        e.pending[e.pending_count] = queued;
        static if (link_managed)
            e.pending_ingress[e.pending_count] = Ingress(ingress && !ingress.destroyed ? ingress : null, ingress !is null);
        ++e.pending_count;
    }

    static Packet* take_pending(ref NeighbourEntry!IP e)
    {
        Packet* oldest = e.pending[0];
        --e.pending_count;
        foreach (i; 0 .. e.pending_count)
        {
            e.pending[i] = e.pending[i + 1];
            static if (link_managed)
                e.pending_ingress[i] = e.pending_ingress[i + 1];
        }
        return oldest;
    }

    void free_pending(ref NeighbourEntry!IP e)
    {
        foreach (i; 0 .. e.pending_count)
            packet_free(e.pending[i]);
        e.pending_count = 0;
    }

    void drain_pending(IP ip, BaseInterface iface)
    {
        while (true)
        {
            NeighbourEntry!IP* e = find(ip, iface);
            if (!e || !e.pending_count || (e.state != NeighbourState.reachable && e.state != NeighbourState.stale))
                return;
            if (!drain)
                return free_pending(*e);
            ubyte[16] link_addr = e.link_addr;
            ubyte link_addr_len = e.link_addr_len;
            drain(take_pending(*e), iface, ip, link_addr[0 .. link_addr_len]);
        }
    }

    Array!(NeighbourEntry!IP) _entries;
    ulong _pending_overflow;
    static if (link_managed)
        uint _attempt;
}


unittest
{
    NeighbourCache!IPv6Addr cache;
    IPv6Addr address = IPv6Addr(0xFE80, 0, 0, 0, 0, 0, 0, 1);
    ubyte[6] first = [ 0, 1, 2, 3, 4, 5 ];
    ubyte[6] second = [ 6, 7, 8, 9, 10, 11 ];

    assert(!cache.advertise(address, null, first[], false, true, true));
    cache.observe(address, null, first[]);
    assert(cache.entries[0].state == NeighbourState.stale);

    assert(cache.advertise(address, null, first[], true, true, true));
    assert(cache.entries[0].state == NeighbourState.reachable);
    assert(cache.entries[0].is_router);

    assert(cache.advertise(address, null, second[], false, false, false));
    assert(cache.entries[0].state == NeighbourState.stale);
    assert(cache.entries[0].link_addr[0 .. first.length] == first[]);

    assert(cache.advertise(address, null, second[], false, false, true));
    assert(cache.entries[0].state == NeighbourState.stale);
    assert(cache.entries[0].link_addr[0 .. second.length] == second[]);
}

unittest
{
    static struct Link
    {
    nothrow @nogc:
        bool allow = true;
        uint requests, drained, dropped;
        ubyte[16] last_link;
        size_t last_length;
        bool request(IPv6Addr, BaseInterface) { ++requests; return allow; }
        void drain(Packet* pkt, BaseInterface, IPv6Addr, const(ubyte)[] link_addr)
        {
            ++drained;
            last_link[0 .. link_addr.length] = link_addr[];
            last_length = link_addr.length;
            packet_free(pkt);
        }
        void unreachable(Packet* pkt, BaseInterface, Ingress) { ++dropped; packet_free(pkt); }
        ResolvePolicy policy(BaseInterface) => ResolvePolicy(3.seconds, 1, 2);
    }

    Link link;
    NeighbourCache!IPv6Addr cache;
    cache.send_request = &link.request;
    cache.drain = &link.drain;
    cache.unreachable = &link.unreachable;
    cache.policy = &link.policy;

    ubyte[8] bytes;
    Packet* make() => alloc_packet!RawFrame(bytes.length);

    IPv6Addr target = IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 5);
    foreach (i; 0 .. 2)
        cache.pend(target, null, make());
    assert(link.requests == 1 && cache.find(target, null).pending_count == 2);

    MonoTime now = getTime();
    cache.tick(now + 2.seconds);
    assert(link.requests == 1 && cache.find(target, null).state == NeighbourState.incomplete);

    ubyte[2] rloc = [ 0xab, 0xcd ];
    cache.manage(target, null, rloc[]);
    assert(link.drained == 2 && link.last_length == 2 && link.last_link[0 .. 2] == rloc[]);

    cache.tick(now + 3600.seconds);
    assert(cache.resolve(target, null) == rloc[]);
    ubyte[6] mac = [ 2, 0, 0, 0, 0, 9 ];
    cache.observe(target, null, mac[]);
    assert(cache.advertise(target, null, mac[], false, true, true));
    assert(cache.resolve(target, null) == rloc[]);
    assert(cache.forget(target, null) && !cache.resolve(target, null));

    link.allow = false;
    IPv6Addr refused = IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 6);
    cache.pend(refused, null, make());
    assert(link.dropped == 1 && cache.find(refused, null).state == NeighbourState.failed);
    assert(cache.find(refused, null).pending_count == 0);

    link.allow = true;
    cache.pend(refused, null, make());
    assert(cache.find(refused, null).state == NeighbourState.incomplete);
    cache.tick(now + 4.seconds);
    assert(link.dropped == 1 && cache.find(refused, null).state == NeighbourState.failed);
    cache.forget(refused, null);
}

unittest
{
    static struct Link
    {
    nothrow @nogc:
        NeighbourCache!IPv6Addr* cache;
        bool allow = true;
        ushort next = 0x100;
        uint reenter, drained, dropped;
        IPv6Addr[4] drained_ip;
        ubyte[2][4] drained_link;
        void flood()
        {
            ubyte[8] bytes;
            uint count = reenter;
            reenter = 0;
            foreach (i; 0 .. count)
                cache.pend(IPv6Addr(0x2001, 0xdb8, 1, 0, 0, 0, 0, next++), null, alloc_packet!RawFrame(bytes.length));
        }
        bool request(IPv6Addr, BaseInterface)
        {
            flood();
            return allow;
        }
        void drain(Packet* pkt, BaseInterface, IPv6Addr ip, const(ubyte)[] link_addr)
        {
            drained_ip[drained] = ip;
            drained_link[drained++][] = link_addr[0 .. 2];
            packet_free(pkt);
            flood();
        }
        void unreachable(Packet* pkt, BaseInterface, Ingress)
        {
            ++dropped;
            packet_free(pkt);
            flood();
        }
    }

    NeighbourCache!IPv6Addr cache;
    Link link = Link(&cache);
    cache.send_request = &link.request;
    cache.drain = &link.drain;
    cache.unreachable = &link.unreachable;

    ubyte[8] bytes;
    IPv6Addr target = IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 7);
    cache.pend(target, null, alloc_packet!RawFrame(bytes.length));
    cache.pend(target, null, alloc_packet!RawFrame(bytes.length));

    link.reenter = 40;
    ubyte[2] rloc = [ 0x0c, 0x00 ];
    cache.manage(target, null, rloc[]);
    assert(link.drained == 2 && cache.entries.length > 40 && cache.find(target, null).pending_count == 0);
    foreach (i; 0 .. 2)
        assert(link.drained_ip[i] == target && link.drained_link[i] == rloc);

    link.reenter = 0;
    IPv6Addr refused = IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 8);
    cache.pend(refused, null, alloc_packet!RawFrame(bytes.length));
    link.allow = false;
    link.reenter = 40;
    cache.tick(getTime() + 2.seconds);
    assert(link.dropped > 40 && cache.find(refused, null).state == NeighbourState.failed);
    foreach (ref e; cache.entries)
        assert(e.managed || (e.state != NeighbourState.incomplete && e.pending_count == 0));
}

unittest
{
    enum Act : ubyte { none, grow, manage, replace, forget }

    static struct Link
    {
    nothrow @nogc:
        NeighbourCache!IPv6Addr* cache;
        IPv6Addr target;
        Act on_policy, on_request, on_drain;
        bool allow = true;
        ushort next = 1;
        uint requests, drained, dropped;

        void act(ref Act pending)
        {
            Act now = pending;
            pending = Act.none;
            ubyte[2] rloc = [ 0x20, 0x00 ];
            final switch (now) with (Act)
            {
                case none:
                    break;
                case grow:
                    foreach (i; 0 .. 40)
                        cache.learn(IPv6Addr(0x2001, 0xdb8, 2, 0, 0, 0, 0, next++), null, rloc[]);
                    break;
                case manage:
                    cache.manage(target, null, rloc[]);
                    break;
                case replace:
                    cache.forget(target, null);
                    bool outer = allow;
                    allow = true;
                    cache.pend(target, null, make());
                    allow = outer;
                    break;
                case forget:
                    cache.forget(target, null);
                    break;
            }
        }
        static Packet* make()
        {
            ubyte[8] bytes;
            return alloc_packet!RawFrame(bytes.length);
        }
        ResolvePolicy policy(BaseInterface) { act(on_policy); return ResolvePolicy(); }
        bool request(IPv6Addr, BaseInterface)
        {
            ++requests;
            bool answer = allow;
            act(on_request);
            return answer;
        }
        void drain(Packet* pkt, BaseInterface, IPv6Addr, const(ubyte)[]) { ++drained; packet_free(pkt); act(on_drain); }
        void unreachable(Packet* pkt, BaseInterface, Ingress) { ++dropped; packet_free(pkt); }
    }

    NeighbourCache!IPv6Addr cache;
    Link link = Link(&cache, IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 9));
    cache.send_request = &link.request;
    cache.drain = &link.drain;
    cache.unreachable = &link.unreachable;
    cache.policy = &link.policy;
    MonoTime now = getTime();

    foreach (i; 1 .. 3)
    {
        link.on_policy = Act.grow;
        cache.pend(link.target, null, Link.make());
        assert(cache.find(link.target, null).pending_count == i && link.requests == 1);
    }
    link.on_policy = Act.grow;
    cache.tick(now + 2.seconds);
    assert(link.requests == 2 && cache.find(link.target, null).retry_count == 2);

    link.on_policy = Act.forget;
    cache.tick(now + 4.seconds);
    assert(link.requests == 2 && !cache.find(link.target, null));
    link.on_policy = Act.manage;
    cache.pend(link.target, null, Link.make());
    assert(link.requests == 2 && link.drained == 1 && cache.find(link.target, null).pending_count == 0);
    cache.forget(link.target, null);

    link.allow = false;
    link.on_request = Act.manage;
    cache.pend(link.target, null, Link.make());
    assert(link.drained == 2 && link.dropped == 0);
    assert(cache.find(link.target, null).managed && cache.find(link.target, null).state == NeighbourState.reachable);
    cache.forget(link.target, null);

    link.on_request = Act.replace;
    cache.pend(link.target, null, Link.make());
    assert(link.dropped == 0 && cache.find(link.target, null).pending_count == 1);
    assert(cache.find(link.target, null).state == NeighbourState.incomplete);

    link.allow = true;
    cache.pend(link.target, null, Link.make());
    link.on_drain = Act.forget;
    ubyte[2] rloc = [ 0x24, 0x00 ];
    cache.manage(link.target, null, rloc[]);
    assert(link.drained == 3 && !cache.find(link.target, null));
}
