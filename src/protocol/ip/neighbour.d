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
}

struct NeighbourCache(IP)
{
nothrow @nogc:

    alias SendRequestDg = void delegate(IP target, BaseInterface iface) nothrow @nogc;
    alias DrainDg       = void delegate(Packet* pkt, BaseInterface iface, const(ubyte)[] link_addr) nothrow @nogc;

    enum uint  retry_interval_ms       = 1000;
    enum ubyte max_retries             = 3;
    enum uint  reachable_time_ms       = 30_000;
    enum uint  stale_probe_interval_ms = 5_000;
    enum ubyte max_stale_probes        = 3;
    enum uint  failed_lifetime_ms      = 60_000;

    SendRequestDg send_request;
    DrainDg       drain;

    void learn(IP ip, BaseInterface iface, const(ubyte)[] link_addr)
    {
        if (link_addr.length == 0 || link_addr.length > 16)
            return;

        MonoTime now = getTime();

        foreach (ref e; _entries[])
        {
            if (e.iface is iface && e.ip == ip)
            {
                e.link_addr[0 .. link_addr.length] = link_addr[];
                e.link_addr_len  = cast(ubyte)link_addr.length;
                e.state          = NeighbourState.reachable;
                e.last_confirmed = now;
                e.retry_count    = 0;
                drain_pending(e);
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
            bool changed = e.link_addr_len != link_addr.length || e.link_addr[0 .. e.link_addr_len] != link_addr;
            if (changed || e.state == NeighbourState.incomplete || e.state == NeighbourState.failed)
            {
                e.link_addr[0 .. link_addr.length] = link_addr[];
                e.link_addr_len = cast(ubyte)link_addr.length;
                e.state = NeighbourState.stale;
                e.retry_count = 0;
            }
            drain_pending(*e);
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
        drain_pending(*entry);
        return true;
    }

    void forget_interface(BaseInterface iface)
    {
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

    // holds `pkt` until `ip` resolves, starting resolution unless it is under way
    void pend(IP ip, BaseInterface iface, Packet* pkt)
    {
        NeighbourEntry!IP* e = find(ip, iface);
        if (e && e.state == NeighbourState.incomplete)
            return queue_pending(*e, pkt);
        debug assert(!e || e.state == NeighbourState.failed, "pend() on a neighbour that resolves");

        if (!e)
        {
            NeighbourEntry!IP n;
            n.ip    = ip;
            n.iface = iface;
            _entries ~= n;
            e = &_entries[$ - 1];
        }
        e.state        = NeighbourState.incomplete;
        e.last_request = getTime();
        e.retry_count  = 1;
        queue_pending(*e, pkt);
        if (send_request)
            send_request(ip, iface);
    }

    void tick(MonoTime now)
    {
        // sending may add or remove entries
        for (size_t i = 0; i < _entries.length; ++i)
        {
            ref e = _entries[i];
            final switch (e.state) with (NeighbourState)
            {
                case incomplete:
                    if (now - e.last_request < retry_interval_ms.msecs)
                        break;
                    if (e.retry_count >= max_retries)
                    {
                        e.state = NeighbourState.failed;
                        e.last_confirmed = now;     // repurposed as failure timestamp
                        free_pending(e);
                        break;
                    }
                    ++e.retry_count;
                    e.last_request = now;
                    if (send_request)
                        send_request(e.ip, e.iface);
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
    void queue_pending(ref NeighbourEntry!IP e, Packet* pkt)
    {
        if (e.pending_count == pending_queue_depth)
        {
            // evict oldest to make room for newest
            packet_free(e.pending[0]);
            foreach (i; 1 .. pending_queue_depth)
                e.pending[i - 1] = e.pending[i];
            --e.pending_count;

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
        ++e.pending_count;
    }

    void free_pending(ref NeighbourEntry!IP e)
    {
        foreach (i; 0 .. e.pending_count)
            packet_free(e.pending[i]);
        e.pending_count = 0;
    }

    void drain_pending(ref NeighbourEntry!IP e)
    {
        if (!drain)
        {
            free_pending(e);
            return;
        }
        // sending may add or remove entries, `e` included
        NeighbourEntry!IP sending = e;
        e.pending_count = 0;
        foreach (pkt; sending.pending[0 .. sending.pending_count])
            drain(pkt, sending.iface, sending.link_addr[0 .. sending.link_addr_len]);
    }

    Array!(NeighbourEntry!IP) _entries;
    ulong _pending_overflow;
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
