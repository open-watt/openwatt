module protocol.zigbee.nwk.routing;

version (zigbee_nwk):

import urt.time;

import protocol.zigbee.nwk.frame;

nothrow @nogc:


enum NwkStatus : ubyte
{
    no_route_available = 0x00,
    tree_link_failure = 0x01,
    non_tree_link_failure = 0x02,
    source_route_failure = 0x0B,
    many_to_one_route_failure = 0x0C,
    address_conflict = 0x0D,
}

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

// nwkLinkStatusPeriod, nwkRouterAgeLimit and nwkcRouteDiscoveryTime
enum Duration link_status_period = 15.seconds;
enum ubyte router_age_limit = 3;
enum Duration route_discovery_time = 10.seconds;

ubyte link_cost(ubyte lqi) pure
{
    static immutable ubyte[6] floor = [200, 160, 120, 90, 60, 30];
    foreach (i, f; floor)
    {
        if (lqi >= f)
            return cast(ubyte)(i + 1);
    }
    return 7;
}

// what a Zigbee router keeps to route: its router neighbours, the routes it has found and the discoveries in progress
struct RoutingTables
{
nothrow @nogc:

    enum ushort none = 0xFFFE;

    struct Neighbour
    {
        ushort address = none;
        ubyte lqi;
        ubyte outgoing_cost;    // 0 until the neighbour reports hearing us
        ubyte age;
    }

    struct Route
    {
        ushort dst = none;
        ushort next_hop;
        ubyte flags;
    }

    struct Discovery
    {
        MonoTime expiry;
        ushort originator;
        ushort sender;
        ushort dst;
        ubyte id;
        ubyte forward_cost;
        ubyte residual_cost;
    }

    void clear()
    {
        _neighbours[] = Neighbour();
        _routes[] = Route();
        _discoveries[] = Discovery();
        _route_next = 0;
    }

    inout(Neighbour)* neighbour(ushort address) inout pure
    {
        foreach (ref n; _neighbours)
        {
            if (n.address == address)
                return &n;
        }
        return null;
    }

    void heard(ushort address, ubyte lqi, ubyte outgoing_cost)
    {
        Neighbour* n = neighbour(address);
        if (n)
            n.lqi = cast(ubyte)((n.lqi * 3 + lqi) / 4);
        else
        {
            n = &_neighbours[0];
            foreach (ref candidate; _neighbours)
            {
                if (candidate.address == none)
                {
                    n = &candidate;
                    break;
                }
                if (candidate.lqi < n.lqi)
                    n = &candidate;
            }
            if (n.address != none)
            {
                if (n.lqi >= lqi)
                    return;
                drop_hop(n.address);
            }
            *n = Neighbour(address, lqi);
        }
        n.outgoing_cost = outgoing_cost;
        n.age = 0;
    }

    void age()
    {
        foreach (ref n; _neighbours)
        {
            if (n.address != none && ++n.age > router_age_limit)
                link_failed(n.address);
        }
    }

    void link_failed(ushort address)
    {
        if (Neighbour* n = neighbour(address))
            *n = Neighbour();
        drop_hop(address);
    }

    // the cost of the link a frame from this neighbour just crossed, taking the worse direction
    ubyte cost(ushort address, ubyte lqi) const pure
    {
        const(Neighbour)* n = neighbour(address);
        ubyte incoming = link_cost(n ? n.lqi : lqi);
        return n && n.outgoing_cost > incoming ? n.outgoing_cost : incoming;
    }

    inout(Route)* route(ushort dst) inout pure
    {
        foreach (ref r; _routes)
        {
            if (r.dst == dst)
                return &r;
        }
        return null;
    }

    void set_route(ushort dst, ushort next_hop, ubyte flags = RouteFlags.none)
    {
        Route* r = route(dst);
        if (!r)
            r = route(none);
        if (!r)
            r = &_routes[_route_next++ % $];
        *r = Route(dst, next_hop, flags);
    }

    void drop_route(ushort dst)
    {
        if (Route* r = route(dst))
            *r = Route();
    }

    void drop_hop(ushort next_hop)
    {
        foreach (ref r; _routes)
        {
            if (r.dst != none && r.next_hop == next_hop)
                r = Route();
        }
    }

    ushort next_hop(ushort dst) const pure
    {
        if (const(Route)* r = route(dst))
            return r.next_hop;
        return neighbour(dst) ? dst : none;
    }

    Discovery* discovery(ushort originator, ubyte id, MonoTime now)
    {
        foreach (ref d; _discoveries)
        {
            if (d.expiry > now && d.originator == originator && d.id == id)
                return &d;
        }
        return null;
    }

    Discovery* add_discovery(ushort originator, ubyte id, ushort dst, ushort sender, ubyte forward_cost, MonoTime now)
    {
        Discovery* slot = &_discoveries[0];
        foreach (ref d; _discoveries)
        {
            if (d.expiry < slot.expiry)
                slot = &d;
        }
        *slot = Discovery(now + route_discovery_time, originator, sender, dst, id, forward_cost, 0xFF);
        return slot;
    }

    // payload is the command from its identifier on; cost is the path cost to carry onward
    RequestAction on_route_request(ushort self, ushort originator, ushort sender, ubyte lqi, const(ubyte)[] payload, MonoTime now, out ubyte path_cost)
    {
        if (payload.length < 6)
            return RequestAction.drop;
        ubyte many_to_one = (payload[1] >> 3) & 3;
        ubyte id = payload[2];
        ushort dst = cast(ushort)(payload[3] | (payload[4] << 8));
        uint total = payload[5] + cost(sender, lqi);
        path_cost = total > 0xFE ? 0xFE : cast(ubyte)total;

        Discovery* d = discovery(originator, id, now);
        if (d)
        {
            if (path_cost >= d.forward_cost)
                return RequestAction.drop;
            d.sender = sender;
            d.forward_cost = path_cost;
        }
        else
            add_discovery(originator, id, dst, sender, path_cost, now);

        if (many_to_one)
        {
            set_route(originator, sender, RouteFlags.many_to_one | RouteFlags.record_required | (many_to_one == 2 ? RouteFlags.no_record_table : 0));
            return RequestAction.relay;
        }
        if (dst != self)
            return RequestAction.relay;
        set_route(originator, sender);
        return RequestAction.reply;
    }

    // forward_to is none when the reply has reached the originator
    bool on_route_reply(ushort self, ushort sender, ubyte lqi, const(ubyte)[] payload, MonoTime now, out ushort forward_to, out ubyte path_cost)
    {
        if (payload.length < 8)
            return false;
        ushort originator = cast(ushort)(payload[3] | (payload[4] << 8));
        ushort responder = cast(ushort)(payload[5] | (payload[6] << 8));
        uint total = payload[7] + cost(sender, lqi);
        path_cost = total > 0xFE ? 0xFE : cast(ubyte)total;

        Discovery* d = discovery(originator, payload[2], now);
        if (!d || responder != d.dst || path_cost >= d.residual_cost)
            return false;
        d.residual_cost = path_cost;
        set_route(responder, sender);
        forward_to = none;
        if (originator != self)
        {
            forward_to = d.sender;
            set_route(originator, d.sender);
        }
        return true;
    }

    // entries ascend by address, as the specification orders them
    size_t format_link_status(ubyte[] buffer) const pure
    {
        size_t count;
        int last = -1;
        while (3 + count * 3 + 3 <= buffer.length)
        {
            const(Neighbour)* next;
            foreach (ref n; _neighbours)
            {
                if (n.address != none && n.address > last && (!next || n.address < next.address))
                    next = &n;
            }
            if (!next)
                break;
            last = next.address;
            buffer[2 + count * 3] = cast(ubyte)next.address;
            buffer[3 + count * 3] = cast(ubyte)(next.address >> 8);
            buffer[4 + count * 3] = cast(ubyte)(link_cost(next.lqi) | (next.outgoing_cost << 4));
            ++count;
        }
        buffer[0] = NwkCommand.link_status;
        buffer[1] = cast(ubyte)(0x60 | count);
        return 2 + count * 3;
    }

    void on_link_status(ushort self, ushort sender, ubyte lqi, const(ubyte)[] payload)
    {
        if (payload.length < 2)
            return;
        size_t count = payload[1] & 0x1F;
        if (payload.length < 2 + count * 3)
            return;
        ubyte outgoing;
        foreach (i; 0 .. count)
        {
            const(ubyte)[] entry = payload[2 + i * 3 .. 5 + i * 3];
            if ((entry[0] | (entry[1] << 8)) == self)
                outgoing = entry[2] & 7;
        }
        heard(sender, lqi, outgoing);
    }

private:

    Neighbour[16] _neighbours;
    Route[16] _routes;
    Discovery[8] _discoveries;
    ubyte _route_next;
}


unittest
{
    assert(link_cost(255) == 1 && link_cost(200) == 1 && link_cost(199) == 2 && link_cost(30) == 6 && link_cost(0) == 7);

    enum ushort self = 0x1000;
    MonoTime now = getTime();
    RoutingTables t;
    t.clear();
    assert(t.next_hop(0x2000) == RoutingTables.none);

    // a neighbour is a hop of its own once it has been heard, and reports how well it hears us
    static immutable ubyte[8] status = [NwkCommand.link_status, 0x62, 0x00, 0x10, 0x13, 0x00, 0x30, 0x11];
    t.on_link_status(self, 0x2000, 220, status[]);
    assert(t.next_hop(0x2000) == 0x2000 && t.neighbour(0x2000).outgoing_cost == 3);
    assert(t.cost(0x2000, 220) == 3 && t.cost(0x4000, 100) == 4);
    t.heard(0x0000, 130, 1);

    ubyte[64] buffer = void;
    assert(t.format_link_status(buffer[]) == 8);
    static immutable ubyte[8] ours = [NwkCommand.link_status, 0x62, 0x00, 0x00, 0x13, 0x00, 0x20, 0x31];
    assert(buffer[0 .. 8] == ours);
    assert(t.format_link_status(buffer[0 .. 7]) == 5 && buffer[1] == 0x61);

    // a request for another device is carried onward with the link's cost added, once per discovery unless it improves
    static immutable ubyte[6] request = [NwkCommand.route_request, 0x00, 0x07, 0x00, 0x50, 0x02];
    ubyte cost;
    assert(t.on_route_request(self, 0x3000, 0x2000, 220, request[], now, cost) == RequestAction.relay && cost == 5);
    assert(t.on_route_request(self, 0x3000, 0x0000, 130, request[], now, cost) == RequestAction.drop);
    assert(t.on_route_request(self, 0x3000, 0x0000, 130, request[0 .. 5], now, cost) == RequestAction.drop);

    // the reply travels back along the hop the request came from and leaves a route in both directions
    static immutable ubyte[8] reply = [NwkCommand.route_reply, 0x00, 0x07, 0x00, 0x30, 0x00, 0x50, 0x01];
    static immutable ubyte[8] stranger = [NwkCommand.route_reply, 0x00, 0x07, 0x00, 0x30, 0x00, 0x51, 0x00];
    ushort forward_to;
    assert(!t.on_route_reply(self, 0x0000, 130, stranger[], now, forward_to, cost));
    assert(t.on_route_reply(self, 0x0000, 130, reply[], now, forward_to, cost) && forward_to == 0x2000 && cost == 4);
    assert(t.next_hop(0x5000) == 0x0000 && t.next_hop(0x3000) == 0x2000);
    assert(!t.on_route_reply(self, 0x0000, 130, reply[], now, forward_to, cost));
    assert(!t.on_route_reply(self, 0x0000, 130, reply[], now + route_discovery_time, forward_to, cost));

    // a request for us is answered, and one of our own is finished by its reply
    static immutable ubyte[6] to_us = [NwkCommand.route_request, 0x00, 0x08, 0x00, 0x10, 0x00];
    assert(t.on_route_request(self, 0x6000, 0x2000, 220, to_us[], now, cost) == RequestAction.reply && cost == 3);
    assert(t.next_hop(0x6000) == 0x2000);
    t.add_discovery(self, 0x21, 0x7000, self, 0, now);
    static immutable ubyte[8] answered = [NwkCommand.route_reply, 0x00, 0x21, 0x00, 0x10, 0x00, 0x70, 0x02];
    assert(t.on_route_reply(self, 0x2000, 220, answered[], now, forward_to, cost) && forward_to == RoutingTables.none);
    assert(t.next_hop(0x7000) == 0x2000);

    // a concentrator's request leaves a route to it that wants a route record, and is never answered
    static immutable ubyte[6] many = [NwkCommand.route_request, 0x08, 0x09, 0xFC, 0xFF, 0x00];
    assert(t.on_route_request(self, 0x0000, 0x2000, 220, many[], now, cost) == RequestAction.relay);
    assert(t.route(0x0000).next_hop == 0x2000 && (t.route(0x0000).flags & RouteFlags.record_required));

    // a failed link takes the neighbour and every route through it; a silent neighbour ages out the same way
    t.link_failed(0x2000);
    assert(t.next_hop(0x2000) == RoutingTables.none && t.next_hop(0x7000) == RoutingTables.none && t.next_hop(0x0000) == 0x0000);
    assert(t.next_hop(0x5000) == 0x0000);
    foreach (i; 0 .. router_age_limit + 1)
        t.age();
    assert(t.next_hop(0x0000) == RoutingTables.none && t.next_hop(0x5000) == RoutingTables.none);
}
