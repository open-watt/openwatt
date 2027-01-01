/// Access points and their clients. These are members of driver.wifi_mac.port.WifiPort, which keeps the state.
module driver.wifi_mac.access_point;

mixin template AccessPointPart()
{
nothrow @nogc:

    void step_aps(MonoTime now)
    {
        step_keys();
        bool[ap_count] occupied;
        Number leaving;
        foreach (ref client; present)
        {
            step_client(client, now);
            occupied[client.ap] |= client.state != ClientState.free;
            leaving += client.state == ClientState.leaving;
        }
        departing = leaving;
        const tick = now >= next_tick;
        if (tick)
            next_tick = now + msecs(50);
        foreach (i; 0 .. aps.length)
        {
            step_ap(i, occupied[i]);
            if (tick && occupied[i] && aps[i].reported && aps[i].secured)
                login(i).tick((now - MonoTime.init).as!"usecs");
        }
        // Clients that only know the older rates change what every beacon says.
        if (mixed != mixed_clients)
        {
            mixed = !mixed;
            foreach (i, ref ap; aps[])
                if (ap.beacons_due)
                    refresh_beacon(i);
        }
    }

    // Radios with room for many clients mostly have few, so nothing looks beyond the last one.
    inout(Client)[] present() inout
        => clients[0 .. with_aps ? client_count : 0];

    // The radio sends this by itself from now on, with its own timestamp and map of sleeping clients.
    void refresh_beacon(size_t which)
    {
        const ap = &aps[which];
        const link = ap_link(which);
        ubyte[512] frame = void;
        size_t size = build_beacon_head!true(frame[], macs[link], ap.hidden ? null : ap.ssid, ap_current, ap.secured);
        const tim = size;
        static immutable ubyte[6] empty = [5, 4, 0, 1, 0, 0];
        frame[size .. size + empty.length] = empty;
        size += empty.length;
        size += build_beacon_tail(frame[size .. $], ap.secured, ap_current);
        size = put_abilities(frame[], size, true, own);
        radio.set_beacon(link, frame[0 .. size], tim);
    }

    bool mixed_clients() const
    {
        foreach (ref client; present)
        {
            if (client.state >= ClientState.answering && client.state <= ClientState.open && !client.ability.ht)
                return true;
        }
        return false;
    }

    bool ap_up() const
    {
        foreach (link; links[first_ap_link .. $])
            if (link == Link.up)
                return true;
        return false;
    }

    // The shared WPA code calls back without saying which access point it serves.
    ref WpaApAuthenticatorFor!0 login(size_t ap) return
    {
        serving = cast(ubyte)ap;
        return aps[ap].authenticator;
    }

    void report_ap(WifiEvent event, size_t ap)
    {
        const vif = cast(WifiVif)(WifiVif.ap + ap);
        report(event, &vif);
    }

    bool configure_ap(int which, ref const WifiApConfig cfg)
    {
        if (which < 0 || which >= aps.length || aps[which].stopping)
            return false;
        auto ap = &aps[which];
        const link = ap_link(which);
        bool other;
        foreach (i, ref a; aps[])
            other |= i != which && a.wanted;
        const secured = cfg.auth == WifiAuth.wpa2_psk;
        // All access points use one channel, and the first to be set up chooses it.
        const ubyte number = other ? ap_channel : cfg.channel ? cfg.channel : fixed_channel ? fixed_channel : index ? 36 : 1;
        if (!runs_ap || !cfg.ssid.length || cfg.ssid.length > 32 || (!secured && cfg.auth != WifiAuth.open))
            return false;
        const password = secured ? cfg.password : null;
        if (secured && (password.length < 8 || password.length > 63))
            return false;
        if (!may_start(number))
        {
            log_warning("wifi", "radio ", index, " may not start an access point on channel ", number, region_known ? " in this country" : " until its country is set");
            return false;
        }
        const same = ap.authenticator.have_pmk && ap.ssid == cfg.ssid && ap.password[0 .. ap.password_length] == password;
        ap.name[0 .. cfg.ssid.length] = cast(const(ubyte)[])cfg.ssid;
        ap.name_length = cast(ubyte)cfg.ssid.length;
        if (!same)
        {
            ap.password[0 .. password.length] = password;
            ap.password_length = cast(ubyte)password.length;
            ap.authenticator.have_pmk = false;
            if (deriving_for == which + 1)
                deriving_for = 0;
        }
        ap_channel = number;
        ap.secured = secured;
        ap.hidden = cfg.hidden;
        ap.isolated = cfg.client_isolation;
        ap.max_clients = cfg.max_clients < Radio.clients ? cfg.max_clients : Radio.clients;
        ap.wanted = true;
        ap.restart = links[link] != Link.down;
        ap.reported = false;
        return true;
    }

    // A key takes most of a second, so they are worked out one at a time in small pieces.
    void step_keys()
    {
        deriving = false;
        foreach (i, ref ap; aps[])
        {
            if (!ap.wanted || ap.has_key)
                continue;
            deriving = true;
            if (deriving_for != i + 1)
            {
                derivation.begin(cast(const(ubyte)[])ap.password[0 .. ap.password_length], ap.name[0 .. ap.name_length], 4096, ap.authenticator.pmk[]);
                deriving_for = cast(ubyte)(i + 1);
            }
            if (!derivation.step(32))
                return;
            deriving_for = 0;
            ap.authenticator.configure_pmk(ap.authenticator.pmk, macs[ap_link(i)], wpa2_psk_ccmp_rsn_ie[]);
            return;
        }
    }

    void step_ap(size_t which, bool occupied)
    {
        auto ap = &aps[which];
        const link = ap_link(which);
        final switch (links[link])
        {
        case Link.down:
            ap.restart = false;
            if (ap.stopping && !occupied)
            {
                ap.stopping = false;
                report_ap(WifiEvent.ap_stopped, which);
                return;
            }
            const joining = station >= Station.clearing && station != Station.connected;
            if (!ap.wanted || !ap.has_key || occupied || joining || scan != Scan.none || links_moving || links[monitor_link] == Link.up)
                return;
            if (!ap_up)
            {
                ap_current = station == Station.connected ? bss.channel : ap_channel;
                ap_width = station == Station.connected ? station_width : fit_width(ap_channel, own.width);
                while (station != Station.connected && ap_width > WifiBandwidth.bw_20mhz && !link_limit(region, index, ap_current, ap_width, true))
                    --ap_width;
                ap_centre = station == Station.connected ? station_centre : centre_channel(ap_current, ap_width);
            }
            if (!link_limit(region, index, ap_current, ap_width, true, ap_centre) || (ap.secured && !ap.authenticator.configure_pmk(ap.authenticator.pmk, macs[link], wpa2_psk_ccmp_rsn_ie[]).succeeded))
            {
                ap.wanted = false;
                report_ap(WifiEvent.ap_stopped, which);
                return;
            }
            ap.group_installed = false;
            if (!ap.created)
                radio.create_link(link);
            ap.created = true;
            start_link(link, ap_current, ap_width, own.ht, ap.name[0 .. ap.name_length], ap.hidden);
            return;

        case Link.starting:
        case Link.stopping:
            return;

        case Link.refused:
            links[link] = Link.down;
            if (!ap.wanted)
                return;
            ap.wanted = false;
            report_ap(WifiEvent.ap_stopped, which);
            return;

        case Link.up:
            if (!ap.wanted || ap.restart)
                return stop_ap(which);
            if (!ap.beacons_due)
            {
                ap.beacons_due = true;
                channel = ap_current;
                refresh_beacon(which);
                radio.raise_link(link, 0, macs[link]);
                // Clients from before a restart still think they are joined, and not every radio passes on what they encrypt.
                static immutable ubyte[6] everyone = 0xff;
                send_away(which, everyone, 2);
            }
            if (!ap.reported)
            {
                ap.reported = true;
                report_ap(WifiEvent.ap_started, which);
            }
            return;
        }
    }

    // Comes again until every client is on its way out.
    void stop_ap(size_t which)
    {
        aps[which].beacons_due = false;
        aps[which].restart = true;
        bool waiting;
        foreach (ref client; present)
        {
            if (client.ap != which || client.state == ClientState.free)
                continue;
            client.rejoin = false;
            if (client.state != ClientState.leaving)
                waiting = client.evict = true;
        }
        if (waiting)
            return;
        radio.lower_link(ap_link(which));
        stop_link(ap_link(which));
    }

    Client* find_client(scope const(ubyte)[] mac, size_t ap)
    {
        foreach (ref client; present)
        {
            if (client.state != ClientState.free && client.ap == ap && client.mac[] == mac)
                return &client;
        }
        return null;
    }

    void release(ref Client client)
    {
        drop_windows(number_of(client));
        client = Client.init;
        while (client_count && clients[client_count - 1].state == ClientState.free)
            --client_count;
    }

    // Moves the clients, so nothing may refer to one meanwhile.
    bool grow()
    {
        const size_t old = clients.length, twice = old ? old * 2 : 1, size = twice < max_clients ? twice : max_clients;
        if (size == old)
            return false;
        auto more = alloc_array!Client(size);
        auto more_logins = alloc_array!WpaApStation(size);
        if (!more || !more_logins)
        {
            free(more);
            free(more_logins);
            return false;
        }
        more[0 .. old] = clients[];
        more_logins[0 .. old] = logins[];
        logins[] = WpaApStation.init;   // leaves no keys behind
        free(clients);
        free(logins);
        clients = more;
        logins = more_logins;
        foreach (ref ap; aps)
            ap.authenticator.stations = logins;
        return true;
    }

    uint number_of(ref const Client client) const
        => cast(uint)(&client - clients.ptr) + 1;

    void step_client(ref Client client, MonoTime now)
    {
        if (client.state == ClientState.free || client.state == ClientState.open && !client.evict)
            return;
        if (client.state == ClientState.leaving)
        {
            if (client.response && !client.rejoin && now < client.deadline)
                return;
            if (client.peers)
            {
                if (now > client.deadline)
                    fault("client did not leave");
                return;
            }
            // The firmware confirms with an unmap, so an address it never mapped just waits a moment.
            if (!client.unmapped && now + msecs(2900) < client.deadline)
                return;
            const again = client.rejoin && links[ap_link(client.ap)] == Link.up;
            if (again)
                admit(client);
            else
                release(client);
            return;
        }
        if (client.evict || now > client.deadline)
        {
            // Each one takes the radio several commands, and it has room for only so many.
            if (departing < most_departing)
            {
                ++departing;
                dismiss(client);
            }
        }
        // The radio can be too busy to take the answer.
        else if (client.state == ClientState.answering && !client.response)
            accept(client);
    }

    void admit(ref Client client)
    {
        routes.leave(slot(client));
        client.state = ClientState.mapping;
        client.rejoin = client.evict = client.moved = false;
        client.heard = Heard.init;
        client.response = 0;
        client.unheard = 0;
        client.deadline = getTime() + seconds(2);
        radio.add_peer(ap_link(client.ap), client.mac);
    }

    void dismiss(ref Client client)
    {
        if (client.state == ClientState.free || client.state == ClientState.leaving)
            return;
        routes.leave(slot(client));
        const was_open = client.state == ClientState.open;
        client.response = 0;
        client.unheard = 0;
        if (client.state >= ClientState.answering && !client.rejoin && !client.moved)
            client.response = cast(ushort)(send_away(client.ap, client.mac, 1) + 1);
        drop_windows(number_of(client));
        aps[client.ap].authenticator.station_leave(client.mac);
        client.state = ClientState.leaving;
        client.evict = client.unmapped = false;
        client.deadline = getTime() + seconds(3);
        radio.remove_peer(ap_link(client.ap), client.mac);
        if (was_open)
            report(WifiEvent.ap_sta_disconnected, client.mac.ptr);
    }

    int send_away(size_t ap, ref const ubyte[6] mac, ushort reason)
    {
        ubyte[32] frame = void;
        const link = ap_link(ap);
        return send_management(link, frame[0 .. build_leave(frame[], Subtype.deauth, mac, macs[link], macs[link], reason)]);
    }

    // A client that missed being dismissed would otherwise go on sending into nothing.
    void turn_away()
    {
        const now = getTime();
        if (now < next_refusal || (original[0] & 0x0c) != 8 || original[10] & 1)
            return;
        foreach (i; 0 .. aps.length)
        {
            const link = ap_link(i);
            if (links[link] != Link.up || original[4 .. 10] != macs[link] || find_client(original[10 .. 16], i))
                continue;
            next_refusal = now + msecs(100);
            const ubyte[6] mac = original[10 .. 16];
            send_away(i, mac, 7);
            return;
        }
    }

    void answer(ref Client client)
    {
        radio.set_peer(ap_link(client.ap), client.mac, number_of(client), client.capability, client.rates[0 .. client.rate_count], client.ability, ap_width, aps[client.ap].secured);
        client.state = ClientState.answering;
        client.deadline = getTime() + seconds(2);
        accept(client);
    }

    void accept(ref Client client)
    {
        const slot = respond(client.ap, client.mac, client.again, 0, cast(ushort)number_of(client), client.ability);
        client.response = cast(ushort)(slot + 1);
    }

    int respond(size_t ap, ref const ubyte[6] to, bool again, ushort status, ushort id, Ability peer = Ability.init)
    {
        ubyte[256] frame = void;
        size_t size = build_assoc_response(frame[], again, to, macs[ap_link(ap)], aps[ap].secured, ap_current, status, id);
        if (peer.ht || peer.wmm)
            size = put_abilities(frame[], size, true, peer);
        return send_management(ap_link(ap), frame[0 .. size]);
    }

    void handle_association(size_t ap, scope const(ubyte)[] frame)
    {
        AssocRequest request;
        const ubyte[6] from = frame[10 .. 16];
        const again = frame[0] == Subtype.reassoc_request;
        if (!parse_assoc_request(frame, request) || request.ssid != aps[ap].name[0 .. aps[ap].name_length])
            return;
        if (aps[ap].secured && !request.wpa2_psk)
        {
            respond(ap, from, again, 43, 0);
            return;
        }
        // A client that changes from one access point to the other has already left the first.
        foreach (i; 0 .. aps.length)
            if (i != ap)
                if (auto before = find_client(from[], i))
                    before.moved = before.evict = true;
        auto client = find_client(from[], ap);
        if (client && (client.state == ClientState.mapping || client.state == ClientState.answering))
            return;
        // A client that tired of waiting asked twice, and the answer to its first request has reached it since.
        if (client && client.state == ClientState.keying && getTime() + msecs(9500) < client.deadline)
            return;
        if (!client)
        {
            uint used;
            foreach (ref candidate; clients)
            {
                if (candidate.state != ClientState.free)
                    used += candidate.ap == ap;
                else if (!client)
                    client = &candidate;
            }
            if (used < aps[ap].max_clients && !client && grow())
                client = &clients[client_count];
            if (!client || used >= aps[ap].max_clients)
            {
                respond(ap, from, again, 17, 0);
                return;
            }
            client.mac = from;
            client.ap = cast(ubyte)ap;
            if (number_of(*client) > client_count)
                client_count = cast(Number)number_of(*client);
        }
        client.again = again;
        client.rates = request.rates;
        client.rate_count = request.rate_count;
        client.ability = common(request.ability);
        client.capability = request.capability;
        if (client.state == ClientState.free)
            return admit(*client);
        client.rejoin = client.evict = true;
    }

    void handle_ap_management(size_t ap, scope const(ubyte)[] frame)
    {
        const link = ap_link(ap);
        const ubyte[6] from = frame[10 .. 16];
        ubyte[256] reply = void;
        if (frame[0] == Subtype.probe_request)
        {
            const name = aps[ap].ssid;
            if (!matches_ap_probe(frame, name, aps[ap].hidden) || radio.transmit_pending > 32)
                return;
            size_t size = build_beacon_head!true(reply[], macs[link], name, ap_current, aps[ap].secured);
            size += build_beacon_tail(reply[size .. $], aps[ap].secured, ap_current);
            size = put_abilities(reply[], size, true, own);
            reply[0] = Subtype.probe_response;
            reply[4 .. 10] = from;
            send_management(link, reply[0 .. size]);
            return;
        }
        if (frame[4 .. 10] != macs[link] || frame[16 .. 22] != macs[link] || from[0] & 1)
            return;
        switch (frame[0])
        {
        case Subtype.auth:
            if (frame.length < 30 || frame[26] != 1 || frame[27])
                return;
            const open_system = !frame[24] && !frame[25];
            const size = build_auth(reply[], from, macs[link], macs[link], 2, open_system ? 0 : 13);
            reply[24] = frame[24];
            reply[25] = frame[25];
            send_management(link, reply[0 .. size]);
            break;
        case Subtype.assoc_request:
        case Subtype.reassoc_request:
            handle_association(ap, frame);
            break;
        case Subtype.deauth:
        case Subtype.disassoc:
            if (auto client = find_client(from[], ap))
            {
                client.rejoin = false;
                client.evict = true;
            }
            break;
        default:
            break;
        }
    }

    void sent(uint slot, bool acknowledged)
    {
        static if (with_aps)
            foreach (ref client; present)
            {
                if (client.response != slot + 1)
                    continue;
                client.response = 0;
                if (client.state == ClientState.leaving)
                {
                    if (!acknowledged && !client.rejoin && ++client.unheard < 4)
                        client.response = cast(ushort)(send_away(client.ap, client.mac, 1) + 1);
                    return;
                }
                if (client.state != ClientState.answering)
                    continue;
                if (!acknowledged)
                {
                    // A busy channel loses acknowledgements, and dropping the client then would cost it the whole login.
                    if (++client.unheard < 4)
                        accept(client);
                    else
                        client.evict = true;
                    return;
                }
                client.deadline = getTime() + seconds(10);
                if (!aps[client.ap].secured)
                    return welcome(client);
                client.state = ClientState.keying;
                if (!login(client.ap).station_join(client.mac))
                    client.evict = true;
                return;
            }
    }

    void welcome(ref Client client)
    {
        client.state = ClientState.open;
        routes.join(slot(client), client.ap, client.mac);
        radio.authorise(ap_link(client.ap), client.mac);
        report(WifiEvent.ap_sta_connected, client.mac.ptr);
    }

    Number slot(ref Client client)
        => cast(Number)(number_of(client) - 1);

    bool forward_air(size_t ap, scope const(ubyte)[] frame, Route path, Number from)
    {
        const link = ap_link(ap);
        bool sent = true;
        if (path.has_copies)
            foreach (i, ref client; present)
                if (routes.sends(path, cast(ubyte)ap, from, cast(Number)i))
                    sent &= send_four(link, client.mac[], frame, client.ability.wmm);
        if (!path.air)
            return sent;
        if (frame[0] & 1)
        {
            foreach (i, ref client; present)
                if (i != from && client.ap == ap && client.state == ClientState.open && !routes.bridges(cast(Number)i))
                    return radio.transmit(link, frame, Encapsulation.ethernet, false, 16) >= 0 && sent;
            return sent;
        }
        // Do not queue an Ethernet unicast without an associated destination.
        auto direct = find_client(frame[0 .. 6], ap);
        if (!direct || direct.state != ClientState.open)
            return sent;
        return radio.transmit(link, frame, Encapsulation.ethernet, false, direct.ability.wmm ? traffic_class(frame) : 16) >= 0 && sent;
    }

    void receive_client(const(ubyte)[] frame, ref Client client)
    {
        import driver.wifi_mac.four : matches;
        if (client.state < ClientState.keying || client.state > ClientState.open)
            return;
        const from = slot(client), ap = client.ap;
        const link = ap_link(ap);
        ubyte[6] dest = frame[0 .. 6];
        if (four_frame())
        {
            if (client.state != ClientState.open || !matches(original[], frame, macs[link][], client.mac[], aps[ap].secured))
                return;
            ubyte[6] source = frame[6 .. 12];
            if (source != client.mac && (find_client(source[], ap) || source == macs[station_link]))
                return;
            routes.bridging(from);
            if (dest == macs[link] && source == client.mac && is_announcement(frame, false))
            {
                auto reply = announcement(client.mac, macs[link], true);
                send_four(link, client.mac[], reply[], client.ability.wmm);
                return;
            }
            routes.learn(ap, from, source);
        }
        else
        {
            // A peer can still be waiting for our reply.
            if (frame[6 .. 12] != client.mac)
                return;
            if (aps[ap].secured && is_key_frame(frame))
            {
                if (dest == macs[link])
                    login(ap).handle_eapol(client.mac, frame[14 .. $]);
                return;
            }
            if (client.state != ClientState.open)
                return;
        }
        if (dest != macs[link])
        {
            const path = routes.route(ap, from, dest);
            if (!aps[ap].isolated)
                forward_air(ap, frame, path, from);
            if (!path.host)
                return;
        }
        if (on_receive)
            on_receive(Wifi(index), cast(WifiVif)(WifiVif.ap + ap), frame);
    }

    // The shared WPA code calls these without saying which radio or access point it serves.
    static bool ap_send_key(const(ubyte)[6] sta, const(ubyte)[] payload)
    {
        return current.send_key_frame(ap_link(current.serving), sta, payload, true);
    }

    static bool ap_install_pair(const(ubyte)[6] sta, const(ubyte)[] key)
        => current.radio.install_key(ap_link(current.serving), sta, 0, false, key);

    // Installing a group key again would restart its packet numbers, so each one goes in once.
    static bool ap_install_group(const(ubyte)[6] sta, ubyte key_index, const(ubyte)[] key, const(ubyte)[] start)
    {
        auto ap = &current.aps[current.serving];
        const link = ap_link(current.serving);
        if (!ap.group_installed)
            ap.group_installed = current.radio.install_key(link, current.macs[link], key_index, true, key);
        return ap.group_installed;
    }

    static void ap_handshake(const(ubyte)[6] sta, bool success, ushort reason)
    {
        auto client = current.find_client(sta[], current.serving);
        if (!client)
            return;
        if (success)
            current.welcome(*client);
        else
            client.evict = true;
    }
}
