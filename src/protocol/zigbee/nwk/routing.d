module protocol.zigbee.nwk.routing;

version (zigbee_nwk):

import protocol.zigbee.nwk.frame;

import router.iface.mac;

nothrow @nogc:


enum RouteFlags : ubyte
{
    none = 0,
    many_to_one = 1,
    record_required = 2,
    no_record_table = 4,
}

enum RequestAction : ubyte
{
    drop,
    reply,
    relay,
}

// how far a device has come that asks to be our child, whether or not it already is
enum Admission : ubyte
{
    none,
    polling,
    responding,
    keying,
}

// milliseconds: nwkLinkStatusPeriod and nwkcRouteDiscoveryTime
enum uint link_status_period = 15_000;
enum uint route_discovery_time = 10_000;
enum ubyte router_age_limit = 3;
// link status periods an association may stand unclaimed
enum ubyte admission_periods = 2;

ubyte link_cost(ubyte lqi) pure
{
    static immutable ubyte[6] floor = [30, 60, 90, 120, 160, 200];
    ubyte cost = 7;
    foreach (f; floor)
        cost -= lqi >= f;
    return cost;
}

// everything known of a device in radio range: its replay counter, its link if it routes, and its standing if it is our child
struct Node
{
    EUI64 eui;              // on-air order
    uint counter;           // the last heard under key_seq
    ushort address;
    ubyte key_seq;
    bool counted;
    ubyte life;             // link status periods until a router neighbour is forgotten; 0 where it is none
    ubyte lqi;
    ubyte outgoing_cost;    // 0 until the neighbour reports hearing us
    ubyte capability;
    bool child;
    Admission admission;
    ubyte offered;          // the capability it asks to be admitted with
    ubyte unclaimed;        // link status periods until a polling admission is given up

    bool known() const pure nothrow @nogc
        => counted || child || admission;
}

struct RoutingTables
{
nothrow @nogc:

    enum ushort none = 0xFFFE;

    struct Route
    {
        ushort dst;
        ushort next_hop;
        ubyte flags;
        bool used;
    }

    struct Discovery
    {
        uint at;            // 0 marks a free slot
        ushort originator;
        ushort sender;
        ushort dst;
        ubyte id;
        ubyte forward_cost;
        ubyte residual_cost;
    }

    Node[24] nodes;

    // the entry of a device heard from address, or a free one for it, which a neighbour known only by address already has;
    // null when the table is full, since forgetting a device would reopen it to replay
    Node* node(const(ubyte)* eui, ushort address) pure
    {
        Node* vacant;
        foreach (ref n; nodes)
        {
            if (n.known)
            {
                if (same(n.eui.b.ptr, eui))
                    return &n;
            }
            else if (n.life ? n.address == address : !vacant)
                vacant = &n;
        }
        return vacant;
    }

    pragma(inline, false) inout(Node)* find(ushort address, bool child) inout pure
    {
        foreach (ref n; nodes)
        {
            if (n.address == address && (n.child || n.admission == Admission.keying || (n.life && !child)))
                return &n;
        }
        return null;
    }

    bool taken(ushort address) const pure
    {
        foreach (ref n; nodes)
        {
            if (n.address == address)
                return true;
        }
        return route(address) !is null;
    }

    static void heard(ref Node n, ubyte lqi, ubyte outgoing_cost) pure
    {
        n.lqi = n.life ? cast(ubyte)((n.lqi * 3 + lqi) / 4) : lqi;
        n.outgoing_cost = outgoing_cost;
        n.life = router_age_limit + 1;
    }

    void age() pure
    {
        foreach (ref n; nodes)
        {
            if (n.life && --n.life == 0)
                drop(n.address, true);
            if (n.admission == Admission.polling && --n.unclaimed == 0)
                n.admission = Admission.none;
        }
    }

    void link_failed(ushort address) pure
    {
        foreach (ref n; nodes)
        {
            if (n.address == address)
                n.life = 0;
        }
        drop(address, true);
    }

    pragma(inline, false) inout(Route)* route(ushort dst) inout pure
    {
        foreach (ref r; _routes)
        {
            if (r.used && r.dst == dst)
                return &r;
        }
        return null;
    }

    void set_route(ushort dst, ushort next_hop, ubyte flags = RouteFlags.none) pure
    {
        Route* r = route(dst);
        if (!r)
        {
            foreach (ref candidate; _routes)
            {
                if (!candidate.used)
                    r = &candidate;
            }
            if (!r)
                r = &_routes[_route_next++ % $];
        }
        *r = Route(dst, next_hop, flags, true);
    }

    // forgets the route to an address, or every route through it
    pragma(inline, false) void drop(ushort address, bool through) pure
    {
        foreach (ref r; _routes)
        {
            if ((through ? r.next_hop : r.dst) == address)
                r.used = false;
        }
    }

    ushort next_hop(ushort dst) const pure
    {
        if (const(Route)* r = route(dst))
            return r.next_hop;
        return find(dst, false) ? dst : none;
    }

    void add_discovery(ushort originator, ubyte id, ushort dst, ushort sender, ubyte forward_cost, uint now) pure
    {
        // they all live equally long, so the next in turn is the oldest
        _discoveries[_discovery_next++ % $] = Discovery(now, originator, sender, dst, id, forward_cost, 0xFF);
    }

    // payload is the command from its identifier on; it is left carrying the cost of the path so far
    RequestAction on_route_request(ushort self, ushort originator, ref const Node sender, ubyte lqi, ubyte[] payload, uint now) pure
    {
        ubyte cost = path_cost(sender, lqi, payload[5]);
        payload[5] = cost;
        ubyte many_to_one = (payload[1] >> 3) & 3;
        ushort dst = get16(&payload[3]);

        if (Discovery* d = discovery(originator, payload[2], now))
        {
            if (cost >= d.forward_cost)
                return RequestAction.drop;
            d.sender = sender.address;
            d.forward_cost = cost;
        }
        else
            add_discovery(originator, payload[2], dst, sender.address, cost, now);

        bool ours = !many_to_one && dst == self;
        if (many_to_one || ours)
            set_route(originator, sender.address, ours ? RouteFlags.none : many_to_one == 2
                      ? RouteFlags.many_to_one | RouteFlags.record_required | RouteFlags.no_record_table
                      : RouteFlags.many_to_one | RouteFlags.record_required);
        return ours ? RequestAction.reply : RequestAction.relay;
    }

    // forward_to is none when the reply has reached the originator; payload is left carrying the cost of the path so far
    bool on_route_reply(ushort self, ref const Node sender, ubyte lqi, ubyte[] payload, uint now, out ushort forward_to) pure
    {
        ubyte cost = path_cost(sender, lqi, payload[7]);
        payload[7] = cost;
        ushort originator = get16(&payload[3]);
        ushort responder = get16(&payload[5]);

        Discovery* d = discovery(originator, payload[2], now);
        if (!d || responder != d.dst || cost >= d.residual_cost)
            return false;
        d.residual_cost = cost;
        set_route(responder, sender.address);
        forward_to = none;
        if (originator != self)
        {
            forward_to = d.sender;
            set_route(originator, forward_to);
        }
        return true;
    }

    // entries ascend by address, as the specification orders them
    size_t format_link_status(ubyte[] buffer) const pure
    {
        size_t length = 2;
        int last = -1;
        while (length + 3 <= buffer.length)
        {
            const(Node)* next;
            foreach (ref n; nodes)
            {
                if (n.life && n.address > last && (!next || n.address < next.address))
                    next = &n;
            }
            if (!next)
                break;
            last = next.address;
            *put16(&buffer[length], last) = cast(ubyte)(link_cost(next.lqi) | (next.outgoing_cost << 4));
            length += 3;
        }
        buffer[0] = NwkCommand.link_status;
        buffer[1] = cast(ubyte)(0x60 | (length / 3));
        return length;
    }

    static void on_link_status(ushort self, ref Node sender, ubyte lqi, const(ubyte)[] payload) pure
    {
        size_t end = 2 + (payload[1] & 0x1F) * 3;
        if (payload.length < end)
            return;
        ubyte outgoing;
        for (size_t i = 2; i < end; i += 3)
        {
            if (get16(&payload[i]) == self)
                outgoing = payload[i + 2] & 7;
        }
        heard(sender, lqi, outgoing);
    }

    // the cost so far and that of the link the frame just crossed, taking the link's worse direction
    static ubyte path_cost(ref const Node sender, ubyte lqi, uint so_far) pure
    {
        ubyte link = link_cost(sender.life ? sender.lqi : lqi);
        if (sender.life && sender.outgoing_cost > link)
            link = sender.outgoing_cost;
        so_far += link;
        return so_far > 0xFE ? 0xFE : cast(ubyte)so_far;
    }

private:

    Route[16] _routes;
    Discovery[8] _discoveries;
    ubyte _route_next;
    ubyte _discovery_next;

    Discovery* discovery(ushort originator, ubyte id, uint now) pure
    {
        foreach (ref d; _discoveries)
        {
            if (d.at && now - d.at < route_discovery_time && d.originator == originator && d.id == id)
                return &d;
        }
        return null;
    }
}


unittest
{
    assert(link_cost(255) == 1 && link_cost(200) == 1 && link_cost(199) == 2 && link_cost(30) == 6 && link_cost(0) == 7);

    enum ushort self = 0x1000;
    uint now = 0xFFFF_F001; // the clock wraps while a discovery is under way
    RoutingTables t;
    assert(t.next_hop(0x2000) == RoutingTables.none);

    static Node* device(ref RoutingTables t, ushort address)
    {
        ubyte[8] eui = cast(ubyte)(address >> 8);
        Node* n = t.node(eui.ptr, address);
        n.eui.b = eui;
        n.address = address;
        n.counted = true;
        return n;
    }

    // a neighbour is a hop of its own once it has been heard, and reports how well it hears us
    static immutable ubyte[8] status = [NwkCommand.link_status, 0x62, 0x00, 0x10, 0x13, 0x00, 0x30, 0x11];
    Node* b = device(t, 0x2000);
    assert(t.next_hop(0x2000) == RoutingTables.none);
    t.on_link_status(self, *b, 220, status[0 .. 7]);
    assert(t.next_hop(0x2000) == RoutingTables.none);
    t.on_link_status(self, *b, 220, status[]);
    assert(t.next_hop(0x2000) == 0x2000 && b.outgoing_cost == 3);
    Node stranger_node;
    assert(t.path_cost(*b, 220, 0) == 3 && t.path_cost(stranger_node, 100, 0) == 4 && t.path_cost(*b, 220, 0xFD) == 0xFE);

    // one known only by its address is recognised when it is first heard under its own
    Node* z = t.node(status.ptr, 0x0000);
    z.address = 0x0000;
    t.heard(*z, 130, 1);
    assert(z !is b && !z.counted && device(t, 0x0000) is z && t.next_hop(0x0000) == 0x0000);

    ubyte[64] buffer = void;
    assert(t.format_link_status(buffer[]) == 8);
    static immutable ubyte[8] ours = [NwkCommand.link_status, 0x62, 0x00, 0x00, 0x13, 0x00, 0x20, 0x31];
    assert(buffer[0 .. 8] == ours);
    assert(t.format_link_status(buffer[0 .. 7]) == 5 && buffer[1] == 0x61);

    // a request for another device is carried onward with the link's cost added, once per discovery unless it improves
    static immutable ubyte[6] request = [NwkCommand.route_request, 0x00, 0x07, 0x00, 0x50, 0x02];
    ubyte[8] p = void;
    p[0 .. 6] = request;
    assert(t.on_route_request(self, 0x3000, *b, 220, p[0 .. 6], now) == RequestAction.relay && p[5] == 5);
    p[0 .. 6] = request;
    assert(t.on_route_request(self, 0x3000, *z, 130, p[0 .. 6], now) == RequestAction.drop);

    // the reply travels back along the hop the request came from and leaves a route in both directions
    now += 0x2000;
    static immutable ubyte[8] reply = [NwkCommand.route_reply, 0x00, 0x07, 0x00, 0x30, 0x00, 0x50, 0x01];
    static immutable ubyte[8] stranger = [NwkCommand.route_reply, 0x00, 0x07, 0x00, 0x30, 0x00, 0x51, 0x00];
    ushort forward_to;
    p = stranger;
    assert(!t.on_route_reply(self, *z, 130, p[], now, forward_to));
    p = reply;
    assert(t.on_route_reply(self, *z, 130, p[], now, forward_to) && forward_to == 0x2000 && p[7] == 4);
    assert(t.next_hop(0x5000) == 0x0000 && t.next_hop(0x3000) == 0x2000);
    p = reply;
    assert(!t.on_route_reply(self, *z, 130, p[], now, forward_to));
    p = reply;
    p[7] = 0;
    assert(!t.on_route_reply(self, *z, 255, p[], now + route_discovery_time, forward_to));

    // a request for us is answered, and one of our own is finished by its reply
    static immutable ubyte[6] to_us = [NwkCommand.route_request, 0x00, 0x08, 0x00, 0x10, 0x00];
    p[0 .. 6] = to_us;
    assert(t.on_route_request(self, 0x6000, *b, 220, p[0 .. 6], now) == RequestAction.reply && p[5] == 3);
    assert(t.next_hop(0x6000) == 0x2000);
    t.add_discovery(self, 0x21, 0x7000, self, 0, now);
    static immutable ubyte[8] answered = [NwkCommand.route_reply, 0x00, 0x21, 0x00, 0x10, 0x00, 0x70, 0x02];
    p = answered;
    assert(t.on_route_reply(self, *b, 220, p[], now, forward_to) && forward_to == RoutingTables.none);
    assert(t.next_hop(0x7000) == 0x2000);

    // a concentrator's request leaves a route to it that wants a route record, and is never answered
    static immutable ubyte[6] many = [NwkCommand.route_request, 0x08, 0x09, 0xFC, 0xFF, 0x00];
    p[0 .. 6] = many;
    assert(t.on_route_request(self, 0x0000, *b, 220, p[0 .. 6], now) == RequestAction.relay);
    assert(t.route(0x0000).next_hop == 0x2000 && t.route(0x0000).flags == (RouteFlags.many_to_one | RouteFlags.record_required));

    // a failed link takes the neighbour and every route through it; a silent neighbour ages out the same way
    t.link_failed(0x2000);
    assert(t.next_hop(0x2000) == RoutingTables.none && t.next_hop(0x7000) == RoutingTables.none && t.next_hop(0x0000) == 0x0000);
    assert(t.next_hop(0x5000) == 0x0000);
    foreach (i; 0 .. router_age_limit + 1)
        t.age();
    assert(t.next_hop(0x0000) == RoutingTables.none && t.next_hop(0x5000) == RoutingTables.none);

    // a device that has been counted keeps its place, and a full table takes no more
    assert(b.counted && device(t, 0x2000) is b);
    foreach (i; 2 .. t.nodes.length)
        device(t, cast(ushort)(0x8000 + (i << 8)));
    ubyte[8] late = 0xEE;
    assert(!t.node(late.ptr, 0x1234));
}
