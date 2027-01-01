module router.iface.ping;

import urt.array;
import urt.inet;
import urt.mem;
import urt.meta.nullable;
import urt.string.format : tconcat;
import urt.time;

import manager.base : dyn_cast, ObjectRef;
import manager.collection : Collection;
import manager.console;
import manager.console.command;
import manager.features;
import manager.plugin;

import router.iface;
import router.iface.address;
import router.iface.endpoint : foreach_ether_station;
import router.iface.ethernet;
import router.iface.mac;
import router.iface.wpan;

nothrow @nogc:


// Each protocol sends a request carrying the id it is given, and returns what it receives through these.

void ping_reply(uint id, InetAddress from, BaseInterface iface, const(char)[] identity = null)
    => ping_reply(id, NetAddress(from), iface, identity);

void ping_reply(uint id, NetAddress from, BaseInterface iface, const(char)[] identity = null)
{
    Ping command;
    Ping.Target* target = claim(id, from, from, iface, false, command);
    if (!target)
        return;
    ++target.replies;
    const rtt = getTime() - target.sent;
    if (identity.length)
        command.session.write_line("reply from ", host(from), ": time=", rtt, " \"", identity, "\"");
    else
        command.session.write_line("reply from ", host(from), ": time=", rtt);
}

void ping_error(uint id, InetAddress to, InetAddress from, BaseInterface iface, const(char)[] error, const(char)[] label, uint value)
{
    Ping command;
    const NetAddress source = NetAddress(from), destination = NetAddress(to);
    if (claim(id, destination, source, iface, true, command))
        command.session.write_line(error, " from ", host(source), ": ", label, value);
}

version (Tiny)
    alias PingAddresses = const(char)[];
else
    alias PingAddresses = const(char)[][];

CommandState ping(Session session, PingAddresses address, Nullable!uint count, Nullable!BaseInterface iface)
{
    BaseInterface selected = iface ? iface.value : null;
    version (Tiny)
        const(char)[][1] addresses = [address];
    else
        alias addresses = address;
    Ping command = alloc!Ping(session, count ? count.value : 4);
    const(char)[] error = addresses.length ? null : bad_address;
    foreach (i, text; addresses)
    {
        NetAddress to;
        if (!parse_ping_address(text, to))
        {
            error = bad_address;
            break;
        }
        if (to.inet.as_ipv6 && to.inet._a.ipv6.scope_id)
        {
            BaseInterface zone = interface_for_scope(to.inet._a.ipv6.scope_id);
            if (!zone || (selected && selected !is zone))
            {
                error = zone ? "zone and iface name different interfaces" : "zone is not an OpenWatt interface";
                break;
            }
            selected = zone;
        }
        version (Tiny)
            command.targets[i].address = to;
        else
            command.targets ~= Ping.Target(to);
    }
    if (error)
    {
        session.write_line(error);
        free(command);
        return null;
    }
    command.bound = selected !is null;
    command.iface = selected;
    return command;
}

final class Ping : CommandState
{
nothrow @nogc:

    struct Target
    {
        NetAddress address;
        MonoTime sent;
        uint id;        // zero once answered
        uint replies;
        Array!NetAddress responders;
    }

    version (Tiny)
        Target[1] targets;
    else
        Array!Target targets;
    ObjectRef!BaseInterface iface;
    bool bound;

    this(Session session, uint count)
    {
        super(session);
        _count = count ? count : 1;
        _active ~= this;
    }

    ~this()
    {
        foreach (i, p; _active[])
            if (p is this)
            {
                _active.removeSwapLast(i);
                break;
            }
    }

    override void request_cancel()
    {
        _state = CommandCompletionState.cancelled;
    }

    // Requests are spread over each second: a half-duplex radio can't hear a reply while it sends the next request.
    override CommandCompletionState update()
    {
        if (_state != CommandCompletionState.in_progress)
            return _state;
        const long elapsed = (getTime() - _last_send).as!"msecs";
        if (_round == _count)
        {
            if (elapsed < 1000)
                return _state;
            foreach (ref t; targets[])
                session.write_line(host(t.address), ": ", t.replies, " replies for ", _count, " requests");
            _state = CommandCompletionState.finished;
        }
        else if ((!_round && !_next) || elapsed * targets.length >= 1000)
        {
            Target* target = &targets[_next];
            if (++_next == targets.length)
            {
                _next = 0;
                ++_round;
            }
            send(*target);
        }
        return _state;
    }

private:
    MonoTime _last_send;
    uint _count, _round, _next;
    CommandCompletionState _state;

    void send(ref Target target)
    {
        if (++_last_id > ushort.max)
            _last_id = 1;
        target.id = _last_id;
        target.responders.clear();
        target.sent = _last_send = getTime();
        BaseInterface via = iface;
        const(char)[] error = bound && !(via && via.running) ? "interface is down" : send_request(target.address, via, target.id);
        if (error)
        {
            session.write_line(host(target.address), ": ", error);
            _state = CommandCompletionState.error;
        }
    }
}


version (unittest)
{
    // A command waiting for one reply, for each protocol's own tests
    struct PingProbe
    {
    nothrow @nogc:
        import urt.string : contains, StringLit;
        import manager.console.session : Session, StringSession;
        import manager.collection : Collection;

        Console* console;
        StringSession session;
        Ping command;

        this(BaseInterface iface)
        {
            console = alloc!Console(null, StringLit!"test.ping-probe");
            session = console.createSession!StringSession();
            command = alloc!Ping(session, 1);
            command.iface = iface;
            command.bound = iface !is null;
            version (Tiny) {} else
                command.targets ~= Ping.Target();
        }

        ~this()
        {
            free(command);
            console.destroy_session(session);
            Collection!Session().update_all();
            free(console);
        }

        void expect(InetAddress from, uint id)
        {
            session.clearOutput();
            command.targets[0].address = NetAddress(from);
            command.targets[0].id = id;
            command.targets[0].replies = 0;
            command.targets[0].responders.clear();
        }

        uint replies()
            => command.targets[0].replies;

        bool printed(const(char)[] text)
            => session.getOutput().contains(text);
    }
}


private:

enum bad_address = has_wpan ? "ping requires an IPv4, IPv6, MAC or WPAN destination address" : "ping requires an IPv4, IPv6 or MAC destination address";

__gshared Array!Ping _active;
__gshared uint _last_id;

const(char)[] send_request(ref const NetAddress to, BaseInterface iface, uint id)
{
    static if (has_wpan)
    if (auto peer = to.as_wpan)
    {
        const(char)[] error = iface ? "WPAN ping requires a WPAN interface" : "no WPAN interface is running";
        foreach (i; Collection!BaseInterface().values)
            if (iface ? i is iface : i.running)
                if (auto radio = dyn_cast!WpanInterface(i))
                    error = radio.ping(*peer, id);
        return error;
    }
    if (auto peer = to.inet.as_ether)
    {
        MACAddress mac;
        mac.b = peer.addr;
        if (mac.is_multicast)
            return "ping is unicast; use discover to enumerate the segment";
        auto station = dyn_cast!EthernetStation(iface);
        if (station)
            station.ping(mac, id);
        else if (iface)
            return "MAC ping requires an Ethernet station";
        else
            foreach_ether_station((EthernetStation s) {
                if (s.running)
                    s.ping(mac, id);
            });
        return null;
    }
    static if (has!"ip_stack")
    {
        version (UseInternalIPStack)
        {
            import protocol.ip : IPModule;
            return get_module!IPModule.ping(to.inet, iface, cast(ushort)id);
        }
        else
            return "IP ping is unavailable in this build";
    }
    else
        return "IP ping is unavailable in this build";
}

// The target a response belongs to. A single host answers once; a group keeps collecting until its next request.
Ping.Target* claim(uint id, ref const NetAddress to, ref const NetAddress from, BaseInterface iface, bool error, out Ping command)
{
    if (!id)
        return null;
    foreach (p; _active[])
    {
        if (p._state != CommandCompletionState.in_progress || (p.bound && (!iface || p.iface.get !is iface)))
            continue;
        foreach (ref t; p.targets[])
        {
            if (t.id != id)
                continue;
            const bool group = is_group(t.address);
            if ((error || !group) && !t.address.same_addr(to))
                return null;
            if (!group)
                t.id = 0;
            else
            {
                foreach (ref r; t.responders[])
                    if (r.same_addr(from))
                        return null;
                if (t.responders.length == 64)
                    return null;
                t.responders ~= from;
            }
            command = p;
            return &t;
        }
    }
    return null;
}

bool is_group(ref const NetAddress a)
{
    static if (has!"ip_stack")
    {
        if (auto v4 = a.inet.as_ipv4)
            return v4.addr.is_multicast || v4.addr == IPAddr.broadcast;
        if (auto v6 = a.inet.as_ipv6)
            return v6.addr.is_multicast;
    }
    return false;
}

const(char)[] host(ref const NetAddress a)
{
    static if (has_wpan)
        if (auto wpan = a.as_wpan)
            return tconcat(*wpan);
    if (auto v4 = a.inet.as_ipv4)
        return tconcat(v4.addr);
    if (auto v6 = a.inet.as_ipv6)
        return tconcat(v6.addr);
    return tconcat(MACAddress(a.inet._a.ether.addr));
}

bool parse_ping_address(const(char)[] text, out NetAddress address)
{
    if (!text.length)
        return false;
    if (address.fromString(text) != text.length)
    {
        // a MAC may leave out its separators
        MACAddress mac;
        if (mac.fromString(text) != text.length)
            return false;
        address = NetAddress(InetAddress(mac.b, 0));
    }
    static if (has_wpan)
        if (address.as_wpan)
            return true;
    return !address.inet.addr_any && !address.inet.port;
}


unittest
{
    import urt.string : contains, StringLit;
    import urt.variant : Variant;

    import manager.collection;
    import manager.console.session : StringSession;

    NetAddress a;
    assert(parse_ping_address("192.0.2.1", a) && a.family == NetFamily.ipv4);
    assert(parse_ping_address("2001:db8::1", a) && a.family == NetFamily.ipv6);
    assert(parse_ping_address("::1", a) && a.family == NetFamily.ipv6);
    assert(parse_ping_address("fe80::1%3", a) && a.inet._a.ipv6.scope_id == 3);
    assert(parse_ping_address("02:13:37:aa:bb:64", a) && a.family == NetFamily.ether);
    assert(parse_ping_address("021337aabb64", a) && a.family == NetFamily.ether);
    assert(parse_ping_address("0213:37aa:bb64", a) && a.family == NetFamily.ether);
    foreach (text; ["", "host.example", "::", "192.0.2.1:80", "[::1]:80", "fe80::1%eth0", "fe80::1%", "fe80::1%3:80", "2001:db8::1junk", "02:13:37:aa:bb:64junk"])
        assert(!parse_ping_address(text, a));

    static class Link : EthernetStation
    {
        enum type_name = "ping-test-link";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Link, id, flags);
            _state = State.running;
        }
        override void medium_tx(Packet* packet)
        {
            ++sent;
            packet_free(packet);
        }
        uint sent;
    }
    Link link = Collection!Link().create("ping-test-link");
    Link other = Collection!Link().create("ping-test-other");
    Console* console = alloc!Console(null, StringLit!"test.ping");
    console.register_command!(ping, "ping")("/", cast(void*)null);
    StringSession session = console.createSession!StringSession();
    scope(exit)
    {
        console.destroy_session(session);
        Collection!Session().update_all();
        free(console);
        link.destroy();
        other.destroy();
        Collection!BaseInterface().update_all();
    }
    Variant result;
    console.execute(session, "/ping address=ff:ff:ff:ff:ff:ff", result);
    assert(session.getOutput().contains("use discover"));
    session.clearOutput();
    console.execute(session, "/ping address=garbage", result);
    assert(session.getOutput().contains(bad_address));
    session.clearOutput();
    assert(!_active.length);

    NetAddress peer = NetAddress(InetAddress(MACAddress(2, 0, 0, 0, 0, 3).b, 0)), stranger = NetAddress(InetAddress(MACAddress(2, 0, 0, 0, 0, 4).b, 0));
    {
        CommandState run = console.execute(session, "/ping address=02:00:00:00:00:03 count=2 iface=ping-test-link", result);
        Ping command = _active[0];
        assert(run && link.sent == 1 && !other.sent);
        uint id = command.targets[0].id;
        ping_reply(id, stranger, link);
        ping_reply(id, peer, other);
        ping_reply(id + 1, peer, link);
        assert(!command.targets[0].replies);
        ping_reply(id, peer, link, "kitchen");
        ping_reply(id, peer, link);
        ping_reply(0, peer, link);
        assert(command.targets[0].replies == 1 && session.getOutput().contains("\"kitchen\""));
        assert(run.update() == CommandCompletionState.in_progress && link.sent == 1);
        command._last_send -= 1.seconds;
        assert(run.update() == CommandCompletionState.in_progress && link.sent == 2);
        command._last_send -= 1.seconds;
        assert(run.update() == CommandCompletionState.finished && !_active.length);
        assert(session.getOutput().contains(": 1 replies for 2 requests"));
        free(run);
    }
    {
        CommandState run = console.execute(session, "/ping address=02:00:00:00:00:03 iface=ping-test-link", result);
        Ping command = _active[0];
        uint id = command.targets[0].id;
        run.request_cancel();
        ping_reply(id, peer, link);
        assert(!command.targets[0].replies && run.update() == CommandCompletionState.finished && !_active.length);
        free(run);
        run = console.execute(session, "/ping address=02:00:00:00:00:03 iface=ping-test-link", result);
        link.disabled(true);
        _active[0]._last_send -= 1.seconds;
        assert(run.update() == CommandCompletionState.finished && session.getOutput().contains("interface is down"));
        free(run);
    }
    version (Tiny) {} else
    {
        other.sent = 0;
        CommandState run = console.execute(session, "/ping address=02:00:00:00:00:03,02:00:00:00:00:04 count=1 iface=ping-test-other", result);
        Ping command = _active[0];
        assert(command.targets.length == 2 && other.sent == 1);
        command._last_send -= 500.msecs;
        run.update();
        assert(other.sent == 2);
        ping_reply(command.targets[0].id, peer, other);
        ping_reply(command.targets[1].id, stranger, other);
        assert(command.targets[0].replies == 1 && command.targets[1].replies == 1);
        run.request_cancel();
        run.update();
        free(run);
    }
    assert(!_active.length);
}
