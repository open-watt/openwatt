/// A simulated radio, which is also the smallest complete one, and the tests that run the Wi-Fi MAC on two of them.
module driver.wifi_mac.testing;

import driver.wifi_mac.ht;
import driver.wifi_mac.mlme;
import driver.wifi_mac.port;
import urt.driver.four_address : announcement;
import urt.driver.wifi;
import urt.driver.wifi_radio;
import urt.time;

nothrow @nogc:

version (unittest)
{
    // Answers every call at the next advance(), and leaves what it sends for the other radio to collect.
    struct TestRadio(ushort places = 4)
    {
    nothrow @nogc:

        enum uint access_points = 2, peers = places + 4;
        enum ubyte streams = 1;
        enum ushort clients = places;

        struct Packet
        {
            ubyte[1600] data;
            ubyte[32] header;
            uint length, slot;
            uint link;
            bool management, native, encrypted, waiting, taken, heard;
        }

        RadioEvents events;
        TestRadio* other;
        ubyte id;
        bool running, settled = true, crowded, scanning, plain, hurried, slow, raw_strangers;
        bool[all] up;
        uint held, refuse, room = peers, number, leaving, wait = 1;
        string error;
        ubyte[6][peers] peer_macs;
        uint[peers] peer_links;
        bool[peers] added, removed;
        uint refused_link;
        ubyte[6] refused_mac;
        bool[all] starting, stopping;
        Packet[32] air;
        Received[4] infos;
        Packet[4] items;    // received frames until the MAC gives them back
        ubyte[512][all] beacons;
        size_t[all] beacon_lengths;
        bool[all] keyed;

        private enum uint all = access_points + 2;

        bool open(ref const RadioSettings, RadioEvents to)
        {
            events = to;
            return true;
        }
        ubyte[6] address(uint link) const
            => [2, 0, 0, 0, id, cast(ubyte)link];
        void set_power(int) {}
        void create_link(uint) {}
        void start_link(uint link, ref const LinkSettings)
        {
            starting[link] = true;
        }
        void stop_link(uint link)
        {
            stopping[link] = true;
        }
        void raise_link(uint link, uint, ref const ubyte[6])
        {
            assert(!is_ap(link) || beacon_lengths[link]);
            up[link] = true;
        }
        void lower_link(uint link)
        {
            up[link] = keyed[link] = false;
        }
        void set_peer(uint, ref const ubyte[6], uint, uint, scope const(ubyte)[], ref const Ability, WifiBandwidth, bool) {}
        void authorise(uint, ref const ubyte[6]) {}
        void stop_scan() {}
        uint transmit_pending() const
            => 0;

        void recycle(uint item)
        {
            assert(items[item].waiting);
            items[item].waiting = false;
            --held;
        }


        Ability ability() const
        {
            Ability found;
            found.wmm = found.ht = !plain;
            return found;
        }

        bool start()
        {
            settled = false;
            running = true;
            return true;
        }

        void stop()
        {
            running = false;
            settled = true;
            peer_links[] = 0;
            added[] = removed[] = false;
            starting[] = stopping[] = false;
            refused_link = leaving = 0;
        }

        void add_peer(uint link, ref const ubyte[6] mac)
        {
            foreach (i; 0 .. room)
            {
                if (peer_links[i])
                    continue;
                peer_links[i] = link + 1;
                peer_macs[i] = mac;
                added[i] = true;
                return;
            }
            refused_link = link + 1;
            refused_mac = mac;
        }

        void remove_peer(uint link, ref const ubyte[6] mac)
        {
            foreach (i, ref known; peer_macs)
            {
                if (peer_links[i] != link + 1 || known != mac)
                    continue;
                removed[i] = true;
                ++leaving;
                assert(leaving <= most_departing);
            }
        }

        void answer()
        {
            foreach (uint link; 0 .. all)
            {
                if (starting[link])
                    events.link_started(link, true);
                if (stopping[link])
                    events.link_stopped(link);
                starting[link] = stopping[link] = false;
            }
            foreach (uint i, ref mac; peer_macs)
            {
                if (added[i])
                    events.peer_added(peer_links[i] - 1, mac, i, true);
                added[i] = false;
                if (!removed[i] || slow)
                    continue;
                removed[i] = false;
                --leaving;
                peer_links[i] = 0;
                events.peer_removed(i);
            }
            if (const link = refused_link)
            {
                refused_link = 0;
                events.peer_added(link - 1, refused_mac, 0, false);
            }
        }

        bool install_key(uint link, ref const ubyte[6], uint, bool, scope const(ubyte)[] key)
        {
            keyed[link] = true;
            return key.length == 16;
        }

        void set_beacon(uint link, scope const(ubyte)[] frame, size_t tim)
        {
            assert(frame[tim .. tim + 2] == cast(const(ubyte)[2])[5, 4]);
            beacons[link][0 .. frame.length] = frame[];
            beacon_lengths[link] = frame.length;
        }

        bool start_scan(ref const WifiScanConfig)
        {
            scanning = true;
            return true;
        }

        int transmit(uint link, scope const(ubyte)[] frame, Encapsulation type, bool plain, uint)
        {
            if (refuse)
            {
                --refuse;
                return -1;
            }
            foreach (i, ref p; air)
            {
                if (p.waiting)
                    continue;
                p.data[0 .. frame.length] = frame[];
                p.length = cast(uint)frame.length;
                p.link = link;
                p.management = type == Encapsulation.management;
                p.native = type == Encapsulation.native;
                p.encrypted = !plain && !p.management && keyed[link];
                p.waiting = true;
                return cast(int)i;
            }
            return -1;
        }

        uint advance()
        {
            answer();
            if (scanning)
            {
                scanning = false;
                foreach (link, length; other.beacon_lengths)
                    if (length && other.up[link])
                        events.management(other.beacons[link][0 .. length], -40, 6);
                events.scan_done(!hurried);
            }
            // Each radio collects its own frames, because a port may only be called from its own advance().
            foreach (ref p; other.air)
            {
                if (!p.waiting || p.taken)
                    continue;
                p.heard = hear(p, other.address(p.link));
                p.taken = true;
            }
            foreach (i, ref p; air)
            {
                if (!p.taken)
                    continue;
                p.waiting = p.taken = false;
                if (p.management)
                    events.sent(cast(uint)i, p.heard);
            }
            return wait;
        }

        bool hear(ref const Packet p, const ubyte[6] from)
        {
            const to = p.management || p.native ? p.data[4 .. 10] : p.data[0 .. 6];
            bool mine = (to[0] & 1) != 0;
            foreach (uint link; 0 .. all)
                mine |= to == address(link);
            if (!mine || !running)
                return false;
            if (p.management)
            {
                events.management(p.data[0 .. p.length], -40, 6);
                return true;
            }
            Received info;
            info.stranger = true;
            foreach (i, ref mac; peer_macs)
            {
                if (!peer_links[i] || mac != from)
                    continue;
                info.stranger = false;
                info.peer = cast(ushort)i;
            }
            info.raw = info.stranger && raw_strangers;
            info.tid = no_tid;
            info.group = (to[0] & 1) != 0;
            info.sequence = cast(ushort)(++number & 0xfff);
            info.packet_number = number;
            info.encryption = p.encrypted ? 6 : 7;
            foreach (uint i, ref item; items)
            {
                if (item.waiting)
                    continue;
                item = p;
                item.waiting = true;
                infos[i] = info;
                ++held;
                events.received(info, i);
                return true;
            }
            return false;
        }

        void header(uint item, ref ubyte[32] dst)
        {
            dst[] = 0;
            dst[0] = 8;
            dst[4 .. 16] = items[item].data[0 .. 12];
            if (items[item].native)
                dst[0 .. 30] = items[item].data[0 .. 30];
        }
        void describe(uint item, ref Received info)
        {
            info = infos[item];
        }

        void unpack(uint item, scope void delegate(const(ubyte)[] packet) nothrow @nogc take)
        {
            auto p = &items[item];
            if (p.native)
            {
                ubyte[1600] frame = void;
                const length = p.length - 24;
                frame[0 .. 6] = p.data[16 .. 22];
                frame[6 .. 12] = p.data[24 .. 30];
                frame[12 .. length] = p.data[36 .. p.length];
                take(frame[0 .. length]);
            }
            else
                take(p.data[0 .. p.length]);
            recycle(item);
        }
    }

    __gshared TestRadio!()[2] test_radios;
    alias FullPort = WifiPort!(TestRadio!());
    alias StationPort = WifiPort!(TestRadio!(), true, false);
    alias ApPort = WifiPort!(TestRadio!(), false, true, false);
    template test_port(Port, uint i)
    {
        __gshared Port test_port;
    }
    __gshared TestRadio!300[2] crowded_radios;
    __gshared WifiPort!(TestRadio!300) crowded_port;
    __gshared uint[WifiEvent.max + 1][2] test_events;
    __gshared uint[WifiVif.max + 1][2] test_frames;

}

// An access point and a station, each from a whole port or from one with only its own half.
version (unittest)
void exchange(Ap, Sta)() nothrow @nogc
{
    alias E = WifiEvent;
    auto ap = &test_port!(Ap, 0), sta = &test_port!(Sta, 1);

    void run(uint milliseconds, scope bool delegate() nothrow @nogc until)
    {
        const end = getTime() + msecs(milliseconds);
        while (!until() && getTime() < end)
        {
            ap.service();
            sta.service();
        }
    }

    // Without 802.11n and WMM on one side, neither side may use them.
    foreach (old; 0 .. 3)
    {
        void prepare(Port)(ref Port p, ubyte i)
        {
            p = Port.init;
            test_events[i][] = 0;
            test_frames[i][] = 0;
            auto radio = &test_radios[i];
            *radio = typeof(*radio).init;
            radio.plain = old == i + 1;
            radio.id = cast(ubyte)(i + 1);
            radio.other = &test_radios[1 - i];
            WifiConfig cfg;
            cfg.channel = 6;
            assert(p.open(*radio, 0, cfg));
        }
        prepare(*ap, 0);
        prepare(*sta, 1);
        ap.on_event = (Wifi, E event, const(void)*) { ++test_events[0][event]; };
        sta.on_event = (Wifi, E event, const(void)*) { ++test_events[1][event]; };
        ap.on_receive = (Wifi, WifiVif vif, const(ubyte)[]) { ++test_frames[0][vif]; };
        sta.on_receive = (Wifi, WifiVif vif, const(ubyte)[]) { ++test_frames[1][vif]; };
        ap.set_mode(WifiMode.ap);
        sta.set_mode(WifiMode.sta);

        WifiApConfig[2] nets;
        nets[0].ssid = "first";
        nets[1].ssid = "second";
        foreach (i, ref net; nets)
        {
            net.password = "correct horse";
            net.auth = WifiAuth.wpa2_psk;
            net.max_clients = 2;
            assert(ap.configure_ap(cast(int)i, net));
        }
        assert(!ap.aps[0].has_key && !ap.aps[1].has_key);
        run(15_000, () => test_events[0][E.ap_started] == 2);
        assert(test_events[0][E.ap_started] == 2);
        foreach (link; first_ap_link .. first_ap_link + 2)
        {
            const beacon = ap.radio.beacons[link][management_header + 12 .. ap.radio.beacon_lengths[link]];
            assert((find_element(beacon, 45).length != 0) == (old != 1) && (find_element(beacon, 61).length != 0) == (old != 1));
            assert(parse_ability(beacon).wmm == (old != 1));
        }

        bool four;
        bool join(const(char)[] ssid, const(char)[] password)
        {
            const joined = test_events[1][E.sta_connected], lost = test_events[1][E.sta_disconnected];
            WifiStaConfig cfg;
            cfg.ssid = ssid;
            cfg.password = password;
            cfg.four_address = four;
            assert(sta.configure_station(cfg));
            sta.join_wanted = true;
            run(15_000, () => test_events[1][E.sta_connected] > joined || test_events[1][E.sta_disconnected] > lost);
            assert(!sta.found && !sta.found_count);
            return test_events[1][E.sta_connected] > joined;
        }

        void leave(uint gone)
        {
            sta.abandon();
            run(4000, () => sta.station == Station.idle && test_events[0][E.ap_sta_disconnected] == gone);
            assert(sta.station == Station.idle && test_events[0][E.ap_sta_disconnected] == gone);
        }

        foreach (i, ref net; nets)
        {
            // The second access point is too busy to send its first reply.
            ap.radio.refuse = i == 0 ? 0 : 1;
            assert(join(net.ssid, "correct horse"));
            run(1000, () => test_events[0][E.ap_sta_connected] == i + 1);
            assert(test_events[0][E.ap_sta_connected] == i + 1);
            const peer = &ap.find_client(sta.macs[station_link][], i).ability;
            assert(peer.ht == !old && peer.wmm == !old && sta.bss.ability.ht == !old && sta.bss.ability.wmm == !old);
            ubyte[60] frame = 0;
            frame[0 .. 6] = ap.macs[ap_link(i)];
            frame[6 .. 12] = sta.macs[station_link];
            frame[12] = 8;
            const vif = cast(WifiVif)(WifiVif.ap + i);
            assert(sta.send(WifiVif.sta, frame));
            frame[0 .. 6] = sta.macs[station_link];
            frame[6 .. 12] = ap.macs[ap_link(i)];
            assert(ap.send(vif, frame));
            run(500, () => test_frames[0][vif] && test_frames[1][WifiVif.sta] == i + 1);
            assert(test_frames[0][vif] == 1 && test_frames[1][WifiVif.sta] == i + 1);
            leave(cast(uint)i + 1);
        }

        assert(!join("absent", "correct horse"));
        // A joining scan that runs out of time still uses what it heard.
        sta.radio.hurried = true;
        assert(join("second", "correct horse"));
        sta.radio.hurried = false;
        leave(3);
        ap.radio.room = 0;
        assert(!join("first", "correct horse"));
        ap.radio.room = ap.radio.peers;
        four = true;
        assert(join("first", "correct horse"));
        run(2000, () => sta.uplink.repeats);
        assert(sta.uplink.bridges && sta.uplink.repeats && !sta.announcements);

        // Returns whether the station passes on a broadcast.
        bool hears(ubyte number, bool four_form)
        {
            ubyte[60] frame = 0;
            frame[0 .. 6] = 0xff;
            frame[6] = 2;
            frame[12] = 8;
            frame[14] = number;
            const heard = test_frames[1][WifiVif.sta];
            if (four_form)
                assert(ap.send_four(first_ap_link, sta.macs[station_link][], frame, false));
            else
                assert(ap.radio.transmit(first_ap_link, frame, Encapsulation.ethernet, false, 16) >= 0);
            run(500, () { foreach (ref p; ap.radio.air) if (p.waiting) return false; return true; });
            sta.service();
            return test_frames[1][WifiVif.sta] > heard;
        }
        assert(hears(1, true) && !hears(1, false) && !hears(2, false));

        // Some access points bridge but send a broadcast in either form, or in both.
        sta.uplink = typeof(sta.uplink).init;
        auto request = announcement(sta.macs[station_link], ap.macs[first_ap_link], false);
        assert(ap.send_four(first_ap_link, sta.macs[station_link][], request[], false));
        run(500, () => sta.uplink.bridges);
        assert(sta.uplink.bridges && !sta.uplink.repeats);
        assert(hears(3, true) && hears(4, false) && !hears(3, false) && !hears(4, true));

        // Stopping one access point dismisses its client and leaves the other running.
        ap.aps[0].wanted = false;
        ap.aps[0].stopping = true;
        run(4000, () => test_events[0][E.ap_stopped] && test_events[1][E.sta_disconnected] >= 3);
        assert(test_events[0][E.ap_stopped] == 1 && !ap.aps[0].beacons_due && ap.aps[1].beacons_due);

        ap.radio.stop();
        ap.close();
        sta.radio.stop();
        sta.close();
    }
}

unittest
{
    exchange!(FullPort, FullPort)();
}

unittest
{
    // A scan that hears too many networks keeps the strongest.
    auto port = &test_port!(FullPort, 0);
    *port = FullPort.init;
    Bss heard;
    heard.ssid_length = 1;
    heard.ssid[0] = 'a';
    foreach (i; 0 .. 300)
    {
        heard.bssid[4] = cast(ubyte)(i >> 8);
        heard.bssid[5] = cast(ubyte)i;
        port.record(heard, cast(byte)(i / 3 - 128));
        assert(port.found_count == (i < 256 ? i + 1 : 256) && port.found.length < 2 * port.found_count + 4);
    }
    foreach (ref known; port.found)
        assert(known.rssi >= -114);
    port.drop_found();
}

unittest
{
    exchange!(ApPort, StationPort)();
    static assert(StationPort.sizeof < FullPort.sizeof && ApPort.sizeof < FullPort.sizeof);
}

unittest
{
    // The radio and the MAC each say how long they can wait, and the earlier one counts.
    auto port = &test_port!(FullPort, 0);
    auto radio = &test_radios[0];
    *port = FullPort.init;
    *radio = typeof(*radio).init;
    radio.other = &test_radios[1];
    test_radios[1] = typeof(*radio).init;
    WifiConfig cfg;
    cfg.channel = 6;
    assert(port.open(*radio, 0, cfg));
    assert(!port.service() && port.running);

    void waits(uint radio_wait, uint expected)
    {
        radio.wait = radio_wait;
        const before = getTime();
        assert(port.service() == !radio_wait);
        assert(port.deadline >= before + msecs(expected) && port.deadline <= getTime() + msecs(expected));
    }
    waits(uint.max, 100);
    waits(3, 3);
    waits(0, 1);
    port.closing = true;
    waits(3, 3);
    waits(0, 1);
    radio.stop();
    assert(!port.service());
    port.close();
}

// Two access points share every place for a client.
unittest
{
    __gshared uint joined, left, stopped;
    joined = left = stopped = 0;
    auto ap = &crowded_port;
    auto far = &crowded_radios[1];
    *ap = typeof(*ap).init;
    foreach (ubyte i, ref radio; crowded_radios)
    {
        radio = typeof(radio).init;
        radio.id = cast(ubyte)(i + 1);
        radio.other = &crowded_radios[1 - i];
    }
    WifiConfig cfg;
    cfg.channel = 6;
    ap.open(crowded_radios[0], 0, cfg);
    ap.on_event = (Wifi, WifiEvent event, const(void)*) {
        joined += event == WifiEvent.ap_sta_connected;
        left += event == WifiEvent.ap_sta_disconnected;
        stopped += event == WifiEvent.ap_stopped;
    };
    ap.set_mode(WifiMode.ap);
    WifiApConfig[2] nets;
    nets[0].ssid = "first";
    nets[0].max_clients = 44;
    nets[1].ssid = "second";
    foreach (i, ref net; nets)
    {
        net.auth = WifiAuth.open;
        assert(ap.configure_ap(cast(int)i, net));
    }
    ap.aps[1].max_clients = 256;    // more than the configuration can say on this platform

    void serve(uint milliseconds, scope bool delegate() nothrow @nogc until)
    {
        const end = getTime() + msecs(milliseconds);
        while (!until() && getTime() < end)
            ap.service();
    }

    assert(!ap.clients.length);
    serve(2000, () => ap.aps[0].beacons_due && ap.aps[1].beacons_due);
    assert(ap.aps[0].beacons_due && ap.aps[1].beacons_due);

    // Each tells the clients of an earlier run to join again.
    uint told;
    static immutable ubyte[6] everyone = 0xff;
    foreach (ref p; ap.radio.air)
        told += p.waiting && p.data[0] == Subtype.deauth && p.data[4 .. 10] == everyone;
    assert(told == 2);

    // One that missed this is told when it next sends, however the radio passes on what strangers send.
    foreach (raw; 0 .. 2)
    {
        ap.radio.raw_strangers = raw != 0;
        ap.next_refusal = MonoTime.init;
        ubyte[60] data = 0;
        data[0 .. 6] = ap.macs[first_ap_link];
        data[6 .. 12] = far.address(0);
        assert(far.transmit(0, data, Encapsulation.ethernet, false, 16) >= 0);
        ap.service();
        far.air[] = far.Packet.init;
        uint refused;
        foreach (ref p; ap.radio.air)
        {
            if (!p.waiting || p.data[0] != Subtype.deauth || p.data[4 .. 10] != far.address(0))
                continue;
            ++refused;
            p.waiting = false;
        }
        assert(refused == 1 && !ap.radio.held);
    }

    static ubyte[6] mac(size_t n) nothrow @nogc
        => [2, 9, 0, 0, cast(ubyte)(n >> 8), cast(ubyte)n];

    void send(scope const(ubyte)[] frame)
    {
        assert(far.transmit(0, frame, Encapsulation.management, false, 16) >= 0);
    }

    void deliver()
    {
        ap.service();
        far.air[] = far.Packet.init;
    }

    void ask(size_t n, size_t which)
    {
        Bss bss;
        bss.bssid = ap.macs[ap_link(which)];
        bss.channel = 6;
        bss.ssid_length = cast(ubyte)nets[which].ssid.length;
        bss.ssid[0 .. bss.ssid_length] = cast(const(ubyte)[])nets[which].ssid;
        ubyte[256] frame = void;
        send(frame[0 .. build_assoc_request(frame[], mac(n), bss, false)]);
    }

    // Returns the answer to a request to join, which the client acknowledges.
    uint join(size_t n, size_t which)
    {
        const from = mac(n);
        uint status = uint.max;
        ask(n, which);
        deliver();
        serve(1000, () {
            foreach (ref p; ap.radio.air)
            {
                if (!p.waiting || p.taken)
                    continue;
                if (p.management && p.data[0] == Subtype.assoc_response && p.data[4 .. 10] == from)
                    status = p.data[26] | p.data[27] << 8;
                p.taken = p.heard = true;
            }
            return status != uint.max;
        });
        ap.service();
        return status;
    }

    void settle(scope bool delegate() nothrow @nogc until)
    {
        serve(4000, () {
            foreach (ref p; ap.radio.air)
                if (p.waiting)
                    p.taken = p.heard = true;
            return until();
        });
        assert(until());
    }

    foreach (n; 0 .. 44)
        assert(join(n, 0) == 0);
    assert(join(44, 0) == 17);
    foreach (n; 44 .. 300)
        assert(join(n, 1) == 0);
    assert(join(300, 1) == 17);
    assert(joined == 300 && ap.client_count == 300 && ap.clients.length == 300 && !left);

    ubyte[60] data = 0;
    data[0 .. 6] = mac(299);
    data[6 .. 12] = ap.macs[ap_link(1)];
    data[12] = 8;
    assert(ap.send(cast(WifiVif)(WifiVif.ap + 1), data));
    settle(() { foreach (ref p; ap.radio.air) if (p.waiting) return false; return true; });

    // The last client's frames arrive out of order.
    __gshared uint heard;
    __gshared ubyte[3] order;
    heard = 0;
    ap.on_receive = (Wifi, WifiVif, const(ubyte)[] frame) { order[heard++] = frame[14]; };
    ushort peer;
    foreach (i, ref known; ap.radio.peer_macs)
        if (ap.radio.peer_links[i] && known == mac(299))
            peer = cast(ushort)i;
    data[0 .. 6] = ap.macs[ap_link(1)];
    data[6 .. 12] = mac(299);
    assert(!ap.sessions);
    ap.session(peer, 0, 8);
    assert(ap.sessions);

    // A session that ends leaves its memory to the next one.
    const first = ap.sessions;
    ap.session(peer, 0, 0);
    ap.step_windows(getTime());
    assert(!ap.sessions && ap.spare_sessions is first);
    ap.session(peer, 0, 8);
    assert(ap.sessions is first && !ap.spare_sessions);
    void arrive(uint item, ubyte number)
    {
        data[14] = number;
        auto packet = &ap.radio.items[item];
        packet.data[0 .. data.length] = data;
        packet.length = data.length;
        packet.waiting = true;
        ++ap.radio.held;
        Received info;
        info.peer = peer;
        info.sequence = number;
        info.encryption = 7;
        ap.radio.infos[item] = info;
        ap.received(info, item);
    }

    static immutable ubyte[3] arrival = [10, 12, 11];
    foreach (uint i, n; arrival)
        arrive(i, n);
    assert(heard == 3 && order == [10, 11, 12] && !ap.radio.held);

    // Isolated clients don't reach each other.
    ap.on_receive = null;
    data[0 .. 6] = mac(100);
    foreach (ubyte isolated; 0 .. 2)
    {
        ap.aps[1].isolated = isolated != 0;
        arrive(0, cast(ubyte)(13 + isolated));
        uint passed;
        foreach (ref p; ap.radio.air)
        {
            passed += p.waiting && p.data[0 .. 6] == mac(100);
            p.waiting = false;
        }
        assert(passed == 1 - isolated && !ap.radio.held);
    }
    ap.aps[1].isolated = false;

    // A place that a client leaves goes to the next one.
    ubyte[32] leave = void;
    const gone = mac(50);
    send(leave[0 .. build_leave(leave[], Subtype.deauth, ap.macs[ap_link(1)], gone, ap.macs[ap_link(1)], 3)]);
    deliver();
    settle(() => left == 1 && !ap.find_client(gone[], 1));
    assert(ap.client_count == 300);
    assert(join(300, 1) == 0 && joined == 301);

    // Clients that join again while the other access point stops wait until the radio has room to remove them.
    ap.radio.slow = true;
    ap.aps[0].wanted = false;
    ap.aps[0].stopping = true;
    ap.service();
    ap.service();
    assert(ap.radio.leaving == most_departing);
    foreach (n; 100 .. 116)
        ask(n, 1);
    deliver();
    assert(ap.radio.leaving == most_departing && left == 1 + most_departing);
    ap.radio.slow = false;
    settle(() => stopped == 1 && joined == 317);
    assert(left == 61 && ap.aps[1].beacons_due);

    ap.aps[1].wanted = false;
    ap.aps[1].stopping = true;
    settle(() => stopped == 2);
    assert(left == 317 && ap.client_count == 0 && !ap.sessions);
    ap.radio.stop();
    ap.close();
    assert(!ap.clients.length && !ap.spare_sessions);
}
