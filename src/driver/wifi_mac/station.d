/// Joining a network and staying on it. These are members of driver.wifi_mac.port.WifiPort, which keeps the state.
module driver.wifi_mac.station;

mixin template StationPart()
{
nothrow @nogc:

    bool configure_station(ref const WifiStaConfig cfg)
    {
        if (!runs_station || !cfg.ssid.length || cfg.ssid.length > 32 || cfg.password.length > 63 || cfg.pmf_required)
        {
            station_message = cfg.pmf_required ? "Protected management frames are not supported" : "Invalid network name or password";
            return false;
        }
        if (station != Station.idle && station != Station.leaving)
            abandon();
        const same = derived && network[0 .. network_length] == cast(const(ubyte)[])cfg.ssid && password[0 .. password_length] == cfg.password;
        network[0 .. cfg.ssid.length] = cast(const(ubyte)[])cfg.ssid;
        network_length = cast(ubyte)cfg.ssid.length;
        password[0 .. cfg.password.length] = cfg.password;
        password_length = cast(ubyte)cfg.password.length;
        station_four = cfg.four_address;
        wanted_bssid = cfg.bssid;
        WifiStaConfig kept;
        kept.ssid = cast(const(char)[])network[0 .. network_length];
        kept.password = password[0 .. password_length];
        kept.bssid = cfg.bssid;
        bool accepted;
        if (same && password_length)
        {
            const pmk = supplicant.pmk;
            accepted = supplicant.configure_precomputed(kept, pmk[]).succeeded;
        }
        else
        {
            derived = false;
            accepted = supplicant.configure_deferred(kept).succeeded;
        }
        if (!accepted)
            station_message = "Invalid network name or password";
        return accepted;
    }

    // Leaves without reporting, because the caller asked for it.
    void abandon()
    {
        join_wanted = false;
        report_loss = false;
        if (station != Station.idle && station != Station.leaving)
            leave_network();
    }

    void step_station(MonoTime now)
    {
        final switch (station)
        {
        case Station.idle:
            if (!join_wanted || !runs_station)
                return;
            join_wanted = false;
            report_loss = true;
            station_message = null;
            station = Station.deriving;
            return;

        case Station.deriving:
            if (!supplicant.pmk_step(64))
                return;
            derived = password_length != 0;
            if (scan != Scan.none)
                return;
            WifiScanConfig cfg;
            cfg.ssid = cast(const(char)[])network[0 .. network_length];
            cfg.bssid = wanted_bssid;
            cfg.channel = 0;
            station = Station.idle;
            if (!request_scan(cfg))
                return fail_station("Could not scan");
            scan_joining = true;
            station = Station.finding;
            return;

        case Station.finding:
            return;

        case Station.clearing:
            const elsewhere = ap_current != bss.channel || ap_width != station_width || ap_centre != station_centre;
            foreach (i; 0 .. aps.length)
                if (links[ap_link(i)] == Link.up && elsewhere)
                    stop_ap(i);
            if (links_moving || (ap_up && elsewhere) || links[monitor_link] == Link.up)
                return;
            station = Station.starting;
            station_deadline = now + seconds(3);
            start_link(station_link, bss.channel, station_width, bss.ability.ht);
            return;

        case Station.starting:
            if (links[station_link] == Link.refused)
                return fail_station("Radio refused the channel");
            if (links[station_link] != Link.up)
                return expire_station(now, "Radio did not start the channel");
            channel = bss.channel;
            station = Station.mapping;
            station_deadline = now + seconds(3);
            radio.add_peer(station_link, bss.bssid);
            return;

        case Station.mapping:
            if (!station_peers)
                return expire_station(now, "Radio did not accept the access point");
            station = Station.authenticating;
            attempts = 0;
            station_deadline = now;
            goto case Station.authenticating;

        case Station.authenticating:
        case Station.associating:
            if (now < station_deadline)
                return;
            if (attempts++ == 4)
                return fail_station(station == Station.authenticating ? "Authentication timed out" : "Association timed out");
            ubyte[256] frame = void;
            const size = station == Station.authenticating ? build_auth(frame[], bss.bssid, macs[station_link], bss.bssid, 1, 0)
                : put_abilities(frame[], build_assoc_request(frame[], macs[station_link], bss, password_length != 0), false, bss.ability);
            send_management(station_link, frame[0 .. size]);
            station_deadline = now + msecs(300);
            return;

        case Station.keying:
            return expire_station(now, "Key exchange timed out, check the password");

        case Station.connected:
            if (now - last_heard > seconds(6))
                fail_station("Access point stopped transmitting");
            else
                step_four(now);
            return;

        case Station.leaving:
            if (links[station_link] == Link.stopping || station_peers)
            {
                if (now > station_deadline)
                    fault("station did not stop");
                return;
            }
            station = Station.idle;
            if (report_loss)
            {
                report_loss = false;
                disconnected(station_message, failure);
            }
            return;
        }
    }

    void expire_station(MonoTime now, const(char)[] message)
    {
        if (now > station_deadline)
            fail_station(message);
    }

    void fail_station(const(char)[] message, ushort reason = 1)
    {
        log_info("wifi", "station ", index, ": ", message, " reason=", reason, " state=", cast(uint)station, " quiet=", (getTime() - last_heard).as!"msecs");
        station_message = message;
        failure = reason;
        leave_network();
    }

    void disconnected(const(char)[] message, int reason)
    {
        const info = WifiStaDisconnectInfo(reason, message);
        report(WifiEvent.sta_disconnected, &info);
    }

    void leave_network()
    {
        end_four();
        if (!running)
        {
            station = Station.idle;
            return;
        }
        if (station == Station.finding && scan_joining && scan != Scan.none)
        {
            scan_joining = false;
            stop_scan();
        }
        drop_windows(0);
        if (station >= Station.associating)
        {
            ubyte[32] frame = void;
            send_management(station_link, frame[0 .. build_leave(frame[], Subtype.deauth, bss.bssid, macs[station_link], bss.bssid, 3)]);
        }
        const active = links[station_link] == Link.up || links[station_link] == Link.starting;
        if (active)
            radio.lower_link(station_link);
        if (station >= Station.mapping)
            radio.remove_peer(station_link, bss.bssid);
        if (active)
            stop_link(station_link);
        else if (links[station_link] == Link.refused)
            links[station_link] = Link.down;
        supplicant.disconnected(3);
        station = Station.leaving;
        station_deadline = getTime() + seconds(3);
    }

    // Picks the strongest match that offers exactly the security that was configured.
    void choose()
    {
        scan_joining = false;
        if (station != Station.finding)
            return;
        int best = -1;
        bool unsuitable;
        foreach (i, ref candidate; found[0 .. found_count])
        {
            const heard = &candidate.bss;
            if (password_length ? !heard.wpa2_psk || heard.pmf_required : heard.privacy)
            {
                unsuitable = true;
                continue;
            }
            if (!link_limit(region, index, heard.channel, WifiBandwidth.bw_20mhz, false) || !heard.interval || !heard.rate_count)
                continue;
            if (best < 0 || candidate.rssi > found[best].rssi)
                best = cast(int)i;
        }
        if (best < 0)
            return fail_station(unsuitable ? "Network security does not match" : "Network not found");
        bss = found[best].bss;
        bss.ability = common(bss.ability);
        station_rssi = found[best].rssi;
        station_width = station_bandwidth(region, index, bss.channel, bss.ability, own.width);
        station_centre = station_width == WifiBandwidth.bw_40mhz ? bss.ability.centre40 : centre_channel(bss.channel, station_width);
        station = Station.clearing;
    }

    void associated(ushort id)
    {
        association = id & 0x3fff;
        radio.set_peer(station_link, bss.bssid, association, bss.capability, bss.rates[0 .. bss.rate_count], bss.ability, station_width, password_length != 0);
        radio.raise_link(station_link, association, bss.bssid);
        heard = Heard.init;
        group_number = 0;
        group_changed = false;
        group_sequence = 0;
        last_heard = getTime();
        station_deadline = last_heard + seconds(10);
        if (!password_length)
            return join_complete();
        station = Station.keying;
        supplicant.begin_association(macs[station_link], wpa2_psk_ccmp_rsn_ie[]);
        supplicant.associated(bss.bssid);
    }

    void join_complete()
    {
        radio.authorise(station_link, bss.bssid);
        station = Station.connected;
        last_heard = getTime();
        begin_four(last_heard);
        report(WifiEvent.sta_connected);
    }

    void handle_station_management(scope const(ubyte)[] frame)
    {
        if (frame[4 .. 10] != macs[station_link])
        {
            // An access point that restarts dismisses everyone at once.
            if (!(frame[4] & 1) || (frame[0] != Subtype.deauth && frame[0] != Subtype.disassoc))
                return;
        }
        switch (frame[0])
        {
        case Subtype.auth:
            if (station != Station.authenticating || frame.length < 30 || frame[26] != 2)
                return;
            if (frame[28] | frame[29])
                return fail_station("Authentication refused", cast(ushort)(frame[28] | frame[29] << 8));
            station = Station.associating;
            attempts = 0;
            station_deadline = MonoTime.init;
            break;
        case Subtype.assoc_response:
            if (station != Station.associating || frame.length < 30)
                return;
            if (frame[26] | frame[27])
                return fail_station("Association refused", cast(ushort)(frame[26] | frame[27] << 8));
            associated(cast(ushort)(frame[28] | frame[29] << 8));
            break;
        case Subtype.deauth:
        case Subtype.disassoc:
            if (station >= Station.authenticating && station <= Station.connected && frame.length >= 26)
                fail_station(station == Station.keying ? "Key exchange refused, check the password" : "Dismissed by the access point", cast(ushort)(frame[24] | frame[25] << 8));
            break;
        default:
            break;
        }
    }

    void end_four()
    {
        uplink = Uplink.init;
        announcements = 0;
    }

    void begin_four(MonoTime now)
    {
        end_four();
        if (station_four)
        {
            announcements = 4;
            announce_at = now;
            step_four(now);
        }
    }

    void step_four(MonoTime now)
    {
        if (!announcements || now < announce_at)
            return;
        --announcements;
        announce_at = now + msecs(300);
        auto frame = announcement(bss.bssid, macs[station_link], false);
        send_four(station_link, bss.bssid[], frame[], bss.ability.wmm);
    }

    bool send_station(scope const(ubyte)[] frame)
    {
        if (station != Station.connected)
            return false;
        if (station_four && frame[0] & 1)
            uplink.sent(frame[6 .. 12], milliseconds(getTime()));
        if (station_four && !is_key_frame(frame) && (uplink.bridges || frame[6 .. 12] != macs[station_link]))
            return send_four(station_link, bss.bssid[], frame, bss.ability.wmm);
        return radio.transmit(station_link, frame, Encapsulation.ethernet, false,
                              bss.ability.wmm ? traffic_class(frame) : 16) >= 0;
    }

    void receive_station(const(ubyte)[] frame)
    {
        import driver.wifi_mac.four : matches;
        if (station != Station.keying && station != Station.connected)
            return;
        const group = (frame[0] & 1) != 0, secured = password_length != 0;
        if (four_frame())
        {
            if (!station_four || station != Station.connected ||
                !matches(original[], frame, macs[station_link][], bss.bssid[], secured))
                return;
            uplink.bridges = true;
            last_heard = getTime();
            if (frame[0 .. 6] == macs[station_link] && frame[6 .. 12] == bss.bssid && is_announcement(frame, true))
            {
                uplink.repeats = true;
                announcements = 0;
                return;
            }
            if (group && !uplink.repeats && uplink.copied(frame, true, milliseconds(last_heard)))
                return;
        }
        else
        {
            if (frame[6 .. 12] == macs[station_link] || (!group && frame[0 .. 6] != macs[station_link]))
                return;
            last_heard = getTime();
            if (secured && is_key_frame(frame))
            {
                if (!group)
                    supplicant.receive_eapol(frame[14 .. $]);
                return;
            }
            if (group && station_four)
            {
                const now = milliseconds(last_heard);
                if (uplink.spare(frame[6 .. 12], now) || uplink.copied(frame, false, now))
                    return;
            }
        }
        if (station == Station.connected && on_receive)
            on_receive(Wifi(index), WifiVif.sta, frame);
    }

    static bool station_send_key(const(ubyte)[] payload)
        => current.send_key_frame(station_link, current.bss.bssid, payload, current.station != Station.connected);

    static bool station_install_pair(const(ubyte)[] key, const(ubyte)[] start)
        => current.radio.install_key(station_link, current.bss.bssid, 0, false, key);

    static bool station_install_group(ubyte key_index, const(ubyte)[] key, const(ubyte)[] start)
    {
        ulong first;
        foreach (i, b; start)
            first |= ulong(b) << i * 8;
        if (current.station == Station.connected)
        {
            current.next_group_number = first;
            current.group_changed = true;
        }
        else
            current.group_number = first;
        return current.radio.install_key(station_link, current.bss.bssid, key_index, true, key);
    }

    static bool station_handshake(ushort reason)
    {
        if (current.station == Station.connected && !reason)
            return true;
        if (reason)
            current.fail_station(wpa_handshake_reason_message(reason), reason);
        else
            current.join_complete();
        return true;
    }
}
