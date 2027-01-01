/// Our own station and access points, for any radio that can send and receive frames.
module driver.wifi_mac.port;

import driver.wifi_mac.access_point : AccessPointPart;
import driver.wifi_mac.channel;
import driver.wifi_mac.ht;
import driver.wifi_mac.mlme;
import driver.wifi_mac.monitor : MonitorPart;
import driver.wifi_mac.region;
import driver.wifi_mac.reorder : ReorderWindow;
import driver.wifi_mac.scan : ScanPart;
import driver.wifi_mac.station : StationPart;
import urt.driver.wifi;
import urt.driver.wifi_radio;
import urt.driver.wpa;
import urt.driver.wpa.beacon : build_beacon_head, build_beacon_tail, matches_ap_probe;
import urt.crypto.pbkdf2 : Pbkdf2Sha1;
import urt.log;
import urt.mem.alloc : alloc, alloc_array, free;
import urt.time;

nothrow @nogc:

enum ushort beacon_interval = 100;
enum uint most_departing = 32;

uint ap_link(size_t ap) pure
    => cast(uint)(first_ap_link + ap);

uint ap_of(uint link) pure
    => link - first_ap_link;

enum Link : ubyte { down, starting, up, refused, stopping }
enum ClientState : ubyte { free, mapping, answering, keying, open, leaving }
enum Station : ubyte { idle, deriving, finding, clearing, starting, mapping, authenticating, associating, keying, connected, leaving }
enum Scan : ubyte { none, waiting, running, stopping }

// The newest frame of each traffic class, to tell repeats and replays.
struct Heard
{
    ushort[no_tid + 1] sequence;     // one above the newest, or zero before the first
    ulong[no_tid + 1] packet_number;
}

// A block-acknowledgement session. Few clients have one, and never for every traffic class.
struct Session
{
    ReorderWindow window;
    Session* next;
    ushort owner;
}

struct Client
{
    ubyte[6] mac;
    ClientState state;
    ubyte ap;
    bool again, rejoin, evict, moved, unmapped;
    ubyte peers, rate_count, unheard;
    byte rssi;
    ushort capability, response;
    ubyte[16] rates;
    Ability ability;
    Heard heard;
    MonoTime deadline;
    Session*[no_tid] windows;
}

struct Found
{
    Bss bss;
    byte rssi;
}

struct AccessPoint
{
nothrow @nogc:
    ubyte[32] name;
    char[63] password = 0;
    ubyte name_length, password_length;
    ushort max_clients;
    bool created, wanted, stopping, restart, reported, secured, hidden, isolated, group_installed, beacons_due;
    WpaApAuthenticatorFor!0 authenticator;

    bool has_key() const
        => !secured || authenticator.have_pmk;
    const(char)[] ssid() const return
        => cast(const(char)[])name[0 .. name_length];
}

/// The state of one radio. An image without a station or access points leaves that half out, and one without a station or the scan command never looks for networks. Everything happens inside service() or a call from the same task, so nothing here takes a lock.
struct WifiPort(Radio, bool with_station = true, bool with_aps = true, bool with_scan = true)
{
nothrow @nogc:

    static assert(check_radio!Radio);
    static assert(with_station || with_aps);
    enum finds_networks = with_scan || with_station;     // joining a network scans for it first
    enum uint ap_count = with_aps ? Radio.access_points : 0, max_clients = with_aps ? Radio.clients : 0;
    enum uint all_links = ap_count + 2;

    alias Number = Table.Id;    // of a client, counted from one, or station_owner
    enum Number station_owner = Number.max;

    Radio* radio;
    WifiReadyCallback on_ready;
    bool busy;
    WifiEventCallback on_event;
    WifiRxCallback on_receive;
    WifiRawRxCallback on_raw;
    MonoTime deadline, retry_at, ready_since;
    WifiMode mode;
    ubyte index, channel, fixed_channel, failures;
    bool opened, closing, started, ready, station_announced;
    Link[all_links] links;
    ubyte[6][all_links] macs;
    Number[Radio.peers] owners;
    Ability own;
    WifiBandwidth ap_width, station_width, width_limit;
    ubyte ap_centre, station_centre;
    WifiRegion region;
    MonoTime next_refusal;
    bool region_known;
    Session* sessions, spare_sessions;  // as many as were ever in use at once
    bool holding;           // frames that wait for an earlier one
    Number passing;
    bool passing_plain;
    ushort sequence;

    // Access points, which share the channel and the client table
    AccessPoint[ap_count] aps;
    Client[] clients;       // grows as they join
    WpaApStation[] logins;  // as long as clients
    Number client_count;    // one above the last client in use
    Number departing;       // clients that the radio is removing
    MonoTime next_tick;
    ubyte ap_channel, ap_current, serving;
    bool mixed, deriving;
    ubyte deriving_for;     // one above the access point, or zero
    Pbkdf2Sha1 derivation;

    // Station
    Station station;
    ubyte network_length, password_length, attempts;
    bool join_wanted, derived, report_loss;
    ubyte station_peers;
    byte station_rssi;
    ubyte[6] wanted_bssid;
    ushort association, failure, group_sequence;
    Heard heard;
    ulong group_number, next_group_number;
    bool group_changed;
    const(char)[] station_message;
    MonoTime station_deadline, last_heard;
    Bss bss;
    static if (with_station)
    {
        ubyte[32] network;
        char[64] password = 0;
        WpaStaSupplicant supplicant;
        Session*[no_tid] station_windows;
    }

    // Scan
    static if (finds_networks)
        Scan scan;
    else
        enum scan = Scan.none;
    bool scan_joining;
    WifiScanConfig scan_config;
    ubyte[32] scan_name;
    MonoTime scan_deadline;
    Found[] found;      // empty unless a scan runs
    ushort found_count;

    bool running() const
        => ready && radio.running;
    bool runs_station() const
        => with_station && opened && (mode == WifiMode.sta || mode == WifiMode.apsta);
    bool runs_ap() const
        => with_aps && opened && (mode == WifiMode.ap || mode == WifiMode.apsta);

    bool open(ref Radio hardware, ubyte port, ref const WifiConfig cfg)
    {
        radio = &hardware;
        index = port;
        closing = false;
        mode = WifiMode.none;
        // 2.4 GHz has room for few 40 MHz channels, so they are only used on request.
        const width = cfg.max_width ? cfg.max_width : port ? 80 : 20;
        width_limit = width < 40 ? WifiBandwidth.bw_20mhz : width < 80 || !port ? WifiBandwidth.bw_40mhz : WifiBandwidth.bw_80mhz;
        region_known = find_wifi_region(cfg.country, region);
        if (!region_known)
        {
            region = unknown_region;
            if (cfg.country[0])
                log_warning("wifi", "country ", cast(const(char)[])cfg.country[], " is not known, so radio ", port, " keeps to what nearly every country allows");
        }
        fixed_channel = cfg.channel;
        channel = cfg.channel;
        failures = 0;
        retry_at = MonoTime.init;
        const settings = RadioSettings(index, cfg.tx_power, width_limit, region_known, &region);
        if (!radio.open(settings, RadioEvents(&link_started, &link_stopped, &peer_added, &peer_removed, &sent, &scan_done, &management, &received, &session, &peer_lost, &beacons_lost)))
            return false;
        opened = true;
        foreach (uint link, ref mac; macs)
            mac = radio.address(link);
        static if (with_aps)
            foreach (ref ap; aps)
            {
                ap.max_clients = Radio.clients;
                ap.authenticator.stations = logins[];
                ap.authenticator.hooks.send_eapol = &ap_send_key;
                ap.authenticator.hooks.install_pairwise_key = &ap_install_pair;
                ap.authenticator.hooks.install_group_key = &ap_install_group;
                ap.authenticator.hooks.handshake_complete = &ap_handshake;
            }
        static if (with_station)
        {
            supplicant.hooks.send_eapol = &station_send_key;
            supplicant.hooks.install_pairwise_key = &station_install_pair;
            supplicant.hooks.install_group_key = &station_install_group;
            supplicant.hooks.auth_done = &station_handshake;
        }
        return true;
    }

    void close()
    {
        on_event = null;
        on_receive = null;
        on_raw = null;
        opened = false;
        assert(radio.settled);
        deadline = MonoTime.init;
        forget();
        foreach (ref ap; aps)
            ap.wanted = false;
        join_wanted = started = false;
        while (spare_sessions)
        {
            auto s = spare_sessions;
            spare_sessions = s.next;
            free(s);
        }
        free(clients);
        free(logins);
        clients = null;
        logins = null;
    }

    void set_mode(WifiMode value)
    {
        mode = value;
        if (!runs_ap)
            foreach (ref ap; aps)
                ap.wanted = false;
        static if (with_station)
            if (!runs_station)
                abandon();
    }

    bool may_start(ubyte number) const
    {
        return link_limit(region, index, number, WifiBandwidth.bw_20mhz, true) != 0;
    }

    void wake()
    {
        if (!busy && on_ready)
            on_ready();
    }

    bool service()
    {
        busy = true;
        const again = serve();
        busy = false;
        return again;
    }

    bool serve()
    {
        if (!opened)
        {
            deadline = MonoTime.init;
            return false;
        }
        const now = getTime();
        current = &this;
        if (closing)
        {
            if (radio.settled)
                return false;
            const delay = radio.advance();
            deadline = radio.settled ? MonoTime.init : now + msecs(delay ? delay : 1);
            return !delay && !radio.settled;
        }
        if (radio.settled)
        {
            if (started)
            {
                started = false;
                log_error("wifi", "radio ", index, " stopped: ", radio.error);
                forget();
                const pause = failures < 5 ? 1 << failures : 30;
                ++failures;
                retry_at = now + seconds(pause);
            }
            if (now < retry_at)
            {
                deadline = retry_at;
                return false;
            }
            started = radio.start();
            if (!started)
            {
                forget();
                retry_at = deadline = now + seconds(30);
                return false;
            }
        }
        const was_ready = ready;
        uint delay = radio.advance();
        const again = !delay;
        if (radio.running)
        {
            if (!was_ready)
                prepare();
            step(now);
            // The interrupt carries traffic. This only has to be soon enough for timeouts.
            const uint pause = !was_ready ? 1 : settled && !holding ? 100 : 10;
            if (pause < delay)
                delay = pause;
        }
        deadline = now + msecs(delay ? delay : 1);
        if (station == Station.connected && announcements && announce_at < deadline)
            deadline = announce_at;
        return station == Station.deriving || deriving || again;
    }

    bool settled() const
    {
        foreach (ref client; present)
        {
            if (client.state != ClientState.free && client.state != ClientState.open)
                return false;
        }
        return !links_moving && scan == Scan.none && (station == Station.idle || station == Station.connected) && !join_wanted;
    }

    // Drops everything that lived in the radio.
    void forget()
    {
        const lost_station = station > Station.deriving && report_loss, lost_scan = scan != Scan.none && !scan_joining;
        ready = monitor_created = monitor_raised = false;
        if (station == Station.deriving)
            join_wanted = true;
        links[] = Link.down;
        owners[] = 0;
        routes.clear();
        static if (with_station)
            end_four();
        static if (with_station)
            station_windows[] = null;
        while (sessions)
        {
            sessions.window = ReorderWindow.init;
            retire(sessions);
        }
        foreach (ref client; present)
        {
            const gone = client.state == ClientState.open;
            aps[client.ap].authenticator.station_leave(client.mac);
            const mac = client.mac;
            client = Client.init;
            if (gone)
                report(WifiEvent.ap_sta_disconnected, mac.ptr);
        }
        client_count = 0;
        station = Station.idle;
        station_peers = 0;
        static if (finds_networks)
            scan = Scan.none;
        foreach (i, ref ap; aps[])
        {
            const lost = ap.stopping || (ap.wanted && ap.reported);
            ap.created = ap.beacons_due = ap.group_installed = ap.reported = ap.stopping = false;
            if (!lost)
                continue;
            ap.wanted = false;
            report_ap(WifiEvent.ap_stopped, i);
        }
        static if (with_station)
            if (lost_station)
                disconnected("Radio restarted", 1);
        if (station_announced)
        {
            station_announced = false;
            report(WifiEvent.sta_stopped);
        }
        static if (finds_networks)
            drop_found();
        if (lost_scan)
            report(WifiEvent.scan_failed);
    }

    void prepare()
    {
        ready = true;
        ready_since = getTime();
        log_info("wifi", "radio ", index, " ready");
        own = radio.ability();
        const most = !own.ht ? WifiBandwidth.bw_20mhz : !own.vht && width_limit > WifiBandwidth.bw_40mhz ? WifiBandwidth.bw_40mhz : width_limit;
        if (own.width > most)
            own.width = most;
        radio.create_link(station_link);
    }

    void step(MonoTime now)
    {
        if (runs_station && !station_announced)
        {
            station_announced = true;
            report(WifiEvent.sta_started);
        }
        else if (!runs_station && station_announced)
        {
            station_announced = false;
            report(WifiEvent.sta_stopped);
        }
        static if (finds_networks)
            step_scan(now);
        static if (with_station)
            step_station(now);
        static if (with_aps)
            step_aps(now);
        step_monitor();
        step_windows(now);
        if (failures && now - ready_since > seconds(60))
            failures = 0;
    }

    static if (finds_networks)
        mixin ScanPart;
    else
        void scan_done(bool) {}
    static if (with_station)
        mixin StationPart;
    mixin AccessPointPart;
    mixin MonitorPart;

    // ---- links ----

    bool start_link(uint link, ubyte number, WifiBandwidth width, bool modern, scope const(ubyte)[] name = null, bool hidden = false)
    {
        LinkSettings settings;
        settings.number = number;
        settings.width = width;
        settings.centre = link == station_link ? station_centre : is_ap(link) ? ap_centre : monitor_centre;
        settings.limit = link_limit(region, index, number, width, is_ap(link), settings.centre);
        settings.interval = link == station_link ? bss.interval : beacon_interval;
        settings.dtim_period = link == station_link && bss.dtim_period ? bss.dtim_period : 1;
        settings.modern = modern;
        settings.hidden = hidden;
        settings.name = name;
        links[link] = settings.limit ? Link.starting : Link.refused;
        if (settings.limit)
            radio.start_link(link, settings);
        return settings.limit != 0;
    }

    // The link counts as down once the radio says so.
    void stop_link(uint link)
    {
        links[link] = Link.stopping;
        radio.stop_link(link);
    }

    size_t put_abilities(ubyte[] dst, size_t p, bool network, ref const Ability peer)
    {
        if (own.ht && (network || peer.ht))
        {
            p = put_ht_capability(dst, p, own);
            if (network)
                p = put_ht_operation(dst, p, ap_current, ap_width, mixed, ap_centre);
            if (own.vht && (network || peer.vht))
            {
                p = put_vht_capability(dst, p, own);
                if (network)
                    p = put_vht_operation(dst, p, ap_current, ap_width);
            }
        }
        return own.wmm && (network || peer.wmm) ? put_wmm(dst, p, network) : p;
    }

    // What a peer can use with this radio.
    Ability common(ref const Ability peer) const
    {
        Ability both = own.ht && peer.ht ? peer : Ability.init;
        both.wmm = own.wmm && peer.wmm;
        both.vht = own.vht && both.vht;
        if (both.width > own.width)
            both.width = own.width;
        return both;
    }

    int send_management(uint link, ubyte[] frame)
    {
        sequence = (sequence + 1) & 0xfff;
        frame[22] = cast(ubyte)(sequence << 4);
        frame[23] = cast(ubyte)(sequence >> 4);
        return radio.transmit(link, frame, Encapsulation.management, false, 16);
    }

    bool send_key_frame(uint link, ref const ubyte[6] to, scope const(ubyte)[] payload, bool plain)
    {
        ubyte[14 + wpa_max_eapol_len] frame = void;
        if (payload.length > wpa_max_eapol_len)
            return false;
        frame[0 .. 6] = to;
        frame[6 .. 12] = macs[link];
        frame[12] = 0x88;
        frame[13] = 0x8e;
        frame[14 .. 14 + payload.length] = payload[];
        const client = is_ap(link) ? find_client(to[], ap_of(link)) : null;
        const wmm = link == station_link ? bss.ability.wmm : client && client.ability.wmm;
        return radio.transmit(link, frame[0 .. 14 + payload.length], Encapsulation.ethernet, plain, wmm && !plain ? 7 : 16) >= 0;
    }

    bool links_moving() const
    {
        foreach (link; links)
        {
            if (link == Link.starting || link == Link.stopping)
                return true;
        }
        return false;
    }

    bool monitor_created, monitor_raised;
    ubyte monitor_channel, monitor_centre;
    WifiBandwidth monitor_width;

    // ---- what the radio reported ----

    void link_started(uint link, bool ok)
    {
        if (link < links.length && links[link] == Link.starting)
            links[link] = ok ? Link.up : Link.refused;
    }

    void link_stopped(uint link)
    {
        if (link < links.length && links[link] == Link.stopping)
            links[link] = Link.down;
    }

    void peer_lost(scope const(ubyte)[] mac)
    {
        bool known;
        foreach (i; 0 .. aps.length)
        {
            if (auto client = find_client(mac, i))
                known = client.evict = true;
        }
        static if (with_station)
            if (!known && station == Station.connected && bss.bssid == mac)
                fail_station("Access point stopped answering");
    }

    void beacons_lost(uint link)
    {
        static if (with_station)
            if (link == station_link && station == Station.connected)
                fail_station("Access point stopped transmitting");
    }

    void management(scope const(ubyte)[] frame, byte rssi, ubyte number)
    {
        // Management frames only, and nothing encrypted, because no peer is offered protection.
        if (frame.length < management_header || frame[0] & 0x0f || frame[1] & 0x40)
            return;
        if (frame[0] == Subtype.beacon || frame[0] == Subtype.probe_response)
        {
            static if (finds_networks)
            {
                Bss heard;
                if (scan >= Scan.running && parse_bss(frame, heard))
                {
                    if (!heard.channel)
                        heard.channel = number;
                    record(heard, rssi);
                }
            }
            if (station >= Station.keying && station <= Station.connected && frame[16 .. 22] == bss.bssid)
            {
                last_heard = getTime();
                station_rssi = rssi;
            }
            return;
        }
        static if (with_aps)
            foreach (i, ref ap; aps[])
                if (ap.beacons_due)
                    handle_ap_management(i, frame);
        static if (with_station)
            if (station >= Station.authenticating && station <= Station.connected && frame[10 .. 16] == bss.bssid && frame[16 .. 22] == bss.bssid)
                handle_station_management(frame);
    }

    void peer_added(uint link, scope const(ubyte)[] mac, uint peer, bool ok)
    {
        if (!ok)
            return peer_refused(link, mac);
        if (peer >= owners.length)
            return;
        if (with_aps && is_ap(link))
        {
            auto client = find_client(mac, ap_of(link));
            if (!client)
                return;
            const owner = cast(Number)number_of(*client);
            if (owners[peer] != owner)
                ++client.peers;
            owners[peer] = owner;
            if (client.state == ClientState.mapping)
                answer(*client);
        }
        else if (with_station && link == station_link && station >= Station.mapping && mac == bss.bssid)
        {
            if (owners[peer] != station_owner)
                ++station_peers;
            owners[peer] = station_owner;
        }
    }

    // The radio has no place left.
    void peer_refused(uint link, scope const(ubyte)[] mac)
    {
        static if (with_station)
            if (link == station_link && station == Station.mapping)
                return fail_station("Radio did not accept the access point");
        auto client = with_aps && is_ap(link) ? find_client(mac, ap_of(link)) : null;
        if (!client || client.state != ClientState.mapping)
            return;
        respond(client.ap, client.mac, client.again, 17, 0);
        release(*client);
    }

    void peer_removed(uint peer)
    {
        if (peer >= owners.length)
            return;
        const owner = owners[peer];
        owners[peer] = 0;
        if (owner == station_owner)
            --station_peers;
        else if (owner)
        {
            auto client = &clients[owner - 1];
            client.unmapped = !--client.peers;
        }
    }

    void received(ref const Received info, uint item)
    {
        const owner = !info.stranger && info.peer < owners.length ? owners[info.peer] : 0;
        if (with_aps && !owner && !info.group && ap_up)
        {
            radio.header(item, original);
            turn_away();
        }
        if (info.raw)
        {
            monitor_rssi = info.rssi;
            return radio.unpack(item, &take_raw);
        }
        if (!owner)
            return radio.recycle(item);
        passing = owner == station_owner ? 0 : owner;
        if (passing)
            clients[passing - 1].rssi = info.rssi;
        else
            station_rssi = info.rssi;
        auto session = info.tid == no_tid || info.group ? null : windows(passing)[info.tid];
        if (!session)
            return pass(info, item);
        if (!session.window.offer(info.sequence, item, getTime(), &pass_held))
            radio.recycle(item);
        if (radio.crowded)
            give_back();
    }

    void session(uint peer, uint tid, uint size)
    {
        const owner = peer < owners.length ? owners[peer] : 0;
        if (!owner || tid >= no_tid)
            return;
        passing = owner == station_owner ? 0 : owner;
        auto place = &windows(passing)[tid];
        if (auto s = *place)
        {
            s.window.close(&pass_held);
            *place = null;
        }
        // Passing those on can dismiss the client.
        if (!size || owners[peer] != owner)
            return;
        // Without memory, frames go on in the order they arrive.
        auto s = spare_sessions;
        if (s)
            spare_sessions = s.next;
        else
            s = alloc!Session();
        if (!s)
            return;
        s.window.open(size);
        s.owner = passing;
        s.next = sessions;
        sessions = s;
        *place = s;
    }

    void step_windows(MonoTime now)
    {
        holding = false;
        for (auto at = &sessions; *at;)
        {
            auto s = *at;
            passing = cast(Number)s.owner;
            if (s.window.held && now - s.window.since > msecs(100))
                s.window.skip(now, &pass_held);
            holding |= s.window.held != 0;
            // Passing a frame on can end a session, so they are only retired here.
            if (s.window.active)
                at = &s.next;
            else
                retire(*at);
        }
    }

    void retire(ref Session* place)
    {
        auto s = place;
        place = s.next;
        s.next = spare_sessions;
        spare_sessions = s;
    }

    // The radio has to have somewhere to put the frames that the held ones wait for.
    void give_back()
    {
        const current = passing, now = getTime();
        for (auto s = sessions; s; s = s.next)
        {
            passing = cast(Number)s.owner;
            while (s.window.held)
                s.window.skip(now, &pass_held);
        }
        passing = current;
    }

    // The station is number 0 and the clients follow.
    ref Session*[no_tid] windows(uint number) return
    {
        static if (with_station)
            if (!number)
                return station_windows;
        return clients[number - 1].windows;
    }

    void drop_windows(uint peer)
    {
        foreach (ref s; windows(peer))
        {
            if (s)
                s.window.close(&radio.recycle);
            s = null;
        }
    }

    void pass_held(uint item)
    {
        Received info;
        radio.describe(item, info);
        pass(info, item);
    }

    // Repeats and replays are judged once for the whole frame, in the order it takes its place.
    void pass(ref const Received info, uint item)
    {
        const secured = passing ? aps[clients[passing - 1].ap].secured : password_length != 0;
        auto last = passing ? &clients[passing - 1].heard : &heard;
        const group = !passing && info.group;
        if (repeated(info, group ? group_sequence : last.sequence[info.tid]))
            return radio.recycle(item);
        passing_plain = secured && info.encryption == unencrypted;
        if (secured && !passing_plain)
        {
            // A new group key counts from its own start, whenever the access point begins to use it.
            if (group && group_changed && info.packet_number <= group_number && info.packet_number > next_group_number)
            {
                group_number = next_group_number;
                group_changed = false;
            }
            auto number = group ? &group_number : &last.packet_number[info.tid];
            if (info.encryption != ccmp || info.packet_number <= *number)
                return radio.recycle(item);
            *number = info.packet_number;
        }
        radio.header(item, original);
        radio.unpack(item, &take);
    }

    void take(const(ubyte)[] frame)
    {
        // Only the key exchange may arrive unencrypted.
        if (frame.length < 14 || (passing_plain && !is_key_frame(frame)))
            return;
        if (with_aps && passing)
            receive_client(frame, clients[passing - 1]);
        static if (with_station)
            if (!passing)
                receive_station(frame);
    }

    byte monitor_rssi;
    enum ubyte ccmp = 6, unencrypted = 7;

    static uint milliseconds(MonoTime now)
        => cast(uint)(now - MonoTime.init).as!"msecs";

    static bool is_key_frame(scope const(ubyte)[] frame)
        => frame[12] == 0x88 && frame[13] == 0x8e;

    static bool repeated(ref const Received info, ref ushort last)
    {
        const next = cast(ushort)(info.sequence + 1);
        if (info.retry && next == last)
            return true;
        last = next;
        return false;
    }

    bool station_four;
    ubyte[32] original;

    // Only the current MPDU may supply a four-address path. Its descriptor is valid until radio.unpack returns.
    bool four_frame() const
        => (original[1] & 3) == 3;

    bool send_four(uint link, scope const(ubyte)[] receiver, scope const(ubyte)[] frame, bool wmm)
    {
        import driver.wifi_mac.four : encode;
        ubyte[1952] packet = void;
        const size = encode(packet[], frame, receiver, macs[link][], is_ap(link) ? aps[ap_of(link)].secured : password_length != 0);
        return size && radio.transmit(link, packet[0 .. size], Encapsulation.native, false, wmm ? traffic_class(frame) : 16) >= 0;
    }

    import urt.driver.four_address : FourAddress, Route, Uplink, announcement, is_announcement;
    alias Table = FourAddress!(max_clients ? max_clients : 1);
    Table routes;
    static if (with_station)
        Uplink uplink;
    ubyte announcements;
    MonoTime announce_at;

    bool send(WifiVif vif, scope const(ubyte)[] frame)
    {
        if (!running || frame.length < 14)
            return false;
        if (vif == WifiVif.sta)
        {
            static if (with_station)
                return send_station(frame);
            else
                return false;
        }
        const ap = cast(ubyte)(vif - WifiVif.ap);
        if (!with_aps || ap >= aps.length || !aps[ap].beacons_due)
            return false;
        if (is_key_frame(frame))
            return forward_air(ap, frame, Route(air: true), Table.host);
        ubyte[6] source = frame[6 .. 12], dest = frame[0 .. 6];
        routes.learn(ap, Table.host, source);
        return forward_air(ap, frame, routes.route(ap, Table.host, dest), Table.host);
    }

    void fault(string message)
    {
        log_error("wifi", "radio ", index, ": ", message, " station=", links[station_link], " monitor=", links[monitor_link], " peers=", station_peers);
        radio.stop();
    }

    void report(WifiEvent event, const(void)* data = null)
    {
        if (on_event)
            on_event(Wifi(index), event, data);
    }

    __gshared WifiPort* current;
}


// The priority bits of an IP or VLAN header, which WMM takes as they are.
uint traffic_class(scope const(ubyte)[] frame) pure
{
    if (frame.length < 16)
        return 0;
    const type = frame[12] << 8 | frame[13];
    return type == 0x0800 ? frame[15] >> 5 : type == 0x86dd ? (frame[14] & 0xf) >> 1 : type == 0x8100 ? frame[14] >> 5 : 0;
}
