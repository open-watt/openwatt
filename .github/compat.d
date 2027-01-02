module router.iface.rdp_compat;

version (unittest):
version (rdp):

import urt.array;
import urt.inet;
import urt.io : writef_to, WriteTarget;
import urt.lifetime : move;
import urt.time;

import router.iface;
import router.iface.endpoint;

import cur = router.iface.rdp;
import old = router.iface.rdp_prev;

nothrow @nogc:

__gshared uint tried, failed, dialling;
__gshared uint[2][7][4] tally;
__gshared uint sort;

struct Sink(alias M)
{
nothrow @nogc:
    uint count;
    uint bad;

    void on_message(M.RDPEndpoint*, const(void)[] message, PCP, ref UDPReceiveInfo)
    {
        ++count;
        const(ubyte)[] b = cast(const(ubyte)[])message;
        foreach (i, v; b)
            if (v != cast(ubyte)(b.length * 3 + i))
                ++bad;
    }

    void on_event(M.RDPEndpoint*, ref const InetAddress, M.RDPEvent)
    {
    }
}

struct Link(alias A, alias B)
{
nothrow @nogc:
    struct Datagram
    {
        Array!ubyte bytes;
        bool to_b;
    }

    struct Seen
    {
        uint ms;
        bool to_b;
        ushort len;
        ubyte[6] bytes;
    }

    Array!Seen trace;
    MonoTime started;

    void mark()
    {
        trace.clear();
        started = time;
    }

    static void dump_sessions(E)(const(char)[] name, E* ep)
    {
        foreach (s; ep._sessions[])
        {
            uint heard = 9, tries = s._open_tries, phase = s._phase, nonce = s._nonce, isn = s._isn;
            uint pn = s._peer_nonce, pi = s._peer_isn, una = s._tx_una, next = s._tx_next, rx = s._rx_next, q = cast(uint)s._queue.length, lim = s._limit;
            static if (is(typeof(s._heard)))
                heard = s._heard;
            writef_to!(WriteTarget.stderr, true)("TRACE {0}: phase {1} tries {2} heard {3} me {4}/{5} peer {6}/{7}", name, phase, tries, heard, nonce, isn, pn, pi);
            writef_to!(WriteTarget.stderr, true)("TRACE   una {0} next {1} rx {2} queue {3} limit {4}", una, next, rx, q, lim);
        }
    }

    void dump(const(char)[] what, uint da, uint db)
    {
        writef_to!(WriteTarget.stderr, true)("TRACE {0}: got a {1} b {2}, bad a {3} b {4}", what, da, db, at_a.bad, at_b.bad);
        dump_sessions("a", a);
        dump_sessions("b", b);
        foreach (ref t; trace[])
        {
            const(char)[] way = t.to_b ? "a>b" : "b>a";
            uint type = t.bytes[0] >> 5, seq = t.bytes[0] & 31;
            writef_to!(WriteTarget.stderr, true)("TRACE {0} {1} type {2} seq {3} len {4}: {5} {6} {7} {8}", t.ms, way, type, seq, t.len, t.bytes[1], t.bytes[2], t.bytes[3], t.bytes[4]);
        }
    }

    A.RDPEndpoint* a;
    B.RDPEndpoint* b;
    Sink!A at_a;
    Sink!B at_b;
    InetAddress addr_a;
    InetAddress addr_b;
    Array!Datagram queue;
    MonoTime time;
    uint seed = 7;
    ubyte loss_percent;

    void from_a(A.RDPEndpoint*, const(ubyte)[] frame, ref const InetAddress peer)
        => carry(frame, true);

    void from_b(B.RDPEndpoint*, const(ubyte)[] frame, ref const InetAddress peer)
        => carry(frame, false);

    void carry(const(ubyte)[] frame, bool to_b)
    {
        if (trace.length < 160)
        {
            Seen t;
            t.ms = cast(uint)(time - started).as!"msecs";
            t.to_b = to_b;
            t.len = cast(ushort)frame.length;
            t.bytes[0 .. frame.length < 6 ? frame.length : 6] = frame[0 .. frame.length < 6 ? frame.length : 6];
            trace ~= t;
        }
        seed = seed * 1103515245 + 12345;
        if (loss_percent && (seed >> 16) % 100 < loss_percent)
            return;
        Datagram d;
        d.bytes ~= frame;
        d.to_b = to_b;
        queue ~= d.move;
    }

    void set_time(MonoTime t)
    {
        time = t;
        cur.g_test_time = t;
        old.g_test_time = t;
    }

    void make_a(bool dial)
    {
        a = A.rdp_create(&at_a.on_message, &at_a.on_event, 4);
        a._test_wire = &from_a;
        a._test_room = 500;
        if (dial)
            assert(a.connect(addr_b));
    }

    void make_b(bool dial)
    {
        b = B.rdp_create(&at_b.on_message, &at_b.on_event, 4);
        b._test_wire = &from_b;
        b._test_room = 500;
        if (dial)
            assert(b.connect(addr_a));
    }

    void pump(uint limit = uint.max)
    {
        for (; limit && !queue.empty; --limit)
        {
            Datagram d = queue.pop_front();
            UDPReceiveInfo info;
            info.rx_time = time;
            info.source = d.to_b ? addr_a : addr_b;
            if (d.to_b)
                b.on_datagram(null, d.bytes[], info);
            else
                a.on_datagram(null, d.bytes[], info);
        }
    }

    void run(uint steps)
    {
        foreach (_; 0 .. steps)
        {
            pump();
            set_time(time + 25.msecs);
            foreach (s; a._sessions[])
                s.on_timer(time);
            foreach (s; b._sessions[])
                s.on_timer(time);
        }
    }

    static Packet* message(ushort len)
    {
        Packet* p = alloc_packet!RawFrame(len);
        foreach (i, ref v; cast(ubyte[])p.payload)
            v = cast(ubyte)(len * 3 + i);
        p.pcp = PCP.be;
        return p;
    }

    // both ways, a short message and the longest
    void exchange(const(char)[] what)
    {
        // an end that restarted is only found out by traffic, and what was in flight to it fails
        a.send(message(20), addr_b);
        b.send(message(20), addr_a);
        run(1200);
        uint na = at_a.count;
        uint nb = at_b.count;
        uint ba = at_a.bad, bb = at_b.bad;
        bool sent = a.send(message(20), addr_b) > 0;
        sent &= a.send(message(1200), addr_b) > 0;
        sent &= b.send(message(20), addr_a) > 0;
        sent &= b.send(message(1200), addr_a) > 0;
        run(1200);
        ++tried;
        ++tally[dialling][sort][0];
        if (!sent || at_a.count != na + 2 || at_b.count != nb + 2 || at_a.bad != ba || at_b.bad != bb
            || !a.established(addr_b) || !b.established(addr_a))
        {
            ++failed;
            ++tally[dialling][sort][1];
        }
    }
}

void scenario(alias A, alias B)()
{
    static immutable ubyte[6] mac_a = [0x02, 0, 0, 0, 0, 0x0A];
    static immutable ubyte[6] mac_b = [0x02, 0, 0, 0, 0, 0x0B];

    foreach (dials; 1 .. 4)
    {
        bool dial_a = (dials & 1) != 0;
        bool dial_b = (dials & 2) != 0;
        dialling = dials;
        Link!(A, B) l;
        l.addr_a = InetAddress(mac_a, 4000);
        l.addr_b = InetAddress(mac_b, 4000);
        l.set_time(MonoTime(1_000_000_000));
        l.make_a(dial_a);
        l.make_b(dial_b);
        l.run(4);
        sort = 0;
        l.exchange("first session");

        l.mark();
        l.a.close_session(l.addr_b);
        l.run(1200);
        sort = 1;
        l.exchange("a closed it");
        l.mark();
        l.b.close_session(l.addr_a);
        l.run(1200);
        sort = 2;
        l.exchange("b closed it");

        // a restart without a word, then whoever dials finds the other's old session
        l.mark();
        l.a.close();
        l.queue.clear();
        l.make_a(dial_a);
        l.run(1200);
        sort = 3;
        l.exchange("a restarted");
        l.mark();
        l.b.close();
        l.queue.clear();
        l.make_b(dial_b);
        l.run(1200);
        sort = 4;
        l.exchange("b restarted");

        // closed again with the handshake at every stage
        foreach (stage; 0 .. 8)
        {
            l.mark();
            if (dial_a)
                l.a.close_session(l.addr_b);
            else
                l.b.close_session(l.addr_a);
            l.pump(stage);
            if (dial_a)
                l.a.close_session(l.addr_b);
            else
                l.b.close_session(l.addr_a);
            l.run(1200);
            sort = 5;
        l.exchange("closed during its handshake");
        }

        // opened over a lossy link
        foreach (uint seed; 1 .. 9)
        {
            l.seed = seed;
            l.loss_percent = 25;
            l.mark();
            if (dial_a)
                l.a.close_session(l.addr_b);
            else
                l.b.close_session(l.addr_a);
            l.run(200);
            l.loss_percent = 0;
            l.run(1200);
            sort = 6;
        l.exchange("opened under loss");
        }
        l.a.close();
        l.b.close();
    }
}

unittest
{
    scope (exit)
    {
        cur.g_test_time = MonoTime.init;
        old.g_test_time = MonoTime.init;
    }
    import urt.rand : srand;
    static void pair(alias A, alias B)(const(char)[] name, bool strict)
    {
        tried = 0;
        tally = typeof(tally).init;
        failed = 0;
        foreach (ulong seed; 0 .. 10)
        {
            srand(seed, 1);
            scenario!(A, B)();
        }
        writef_to!(WriteTarget.stderr, true)("EVIDENCE {0}: {1} exchanges, {2} failed", name, tried, failed);
        static immutable string[7] kinds = ["first", "a closed", "b closed", "a restarted", "b restarted", "mid-handshake", "loss"];
        foreach (d; 1 .. 4)
            foreach (k; 0 .. 7)
                if (tally[d][k][1])
                    writef_to!(WriteTarget.stderr, true)("EVIDENCE   dials {0} {1}: {2} of {3}", d, kinds[k], tally[d][k][1], tally[d][k][0]);
        assert(!strict || !failed);
    }
    pair!(old, old)("old with old", false);
    pair!(cur, old)("new with old", false);
    pair!(old, cur)("old with new", false);
    pair!(cur, cur)("new with new", true);
}
