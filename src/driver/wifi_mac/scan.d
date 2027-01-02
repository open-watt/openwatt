/// Looking for networks, for the user or before a join. These are members of driver.wifi_mac.port.WifiPort, which keeps the state.
module driver.wifi_mac.scan;

mixin template ScanPart()
{
nothrow @nogc:

    bool request_scan(ref const WifiScanConfig cfg)
    {
        if (!opened || closing || scan != Scan.none || cfg.ssid.length > 32 || (cfg.channel && !frequency(index, cfg.channel)))
            return false;
        if (station > Station.idle && station < Station.connected)
            return false;
        scan_config = cfg;
        scan_name[0 .. cfg.ssid.length] = cast(const(ubyte)[])cfg.ssid;
        scan_config.ssid = cast(const(char)[])scan_name[0 .. cfg.ssid.length];
        scan_joining = false;
        scan = Scan.waiting;
        return true;
    }

    void stop_scan()
    {
        if (scan_joining)
            return;
        if (scan == Scan.waiting)
            scan = Scan.none;
        else if (scan == Scan.running)
        {
            scan = Scan.stopping;
            radio.stop_scan();
        }
    }

    void step_scan(MonoTime now)
    {
        if (scan == Scan.waiting && !links_moving)
            begin_scan(now);
        else if (scan >= Scan.running && now > scan_deadline)
            fault("scan did not finish");
    }

    void begin_scan(MonoTime now)
    {
        found_count = 0;
        scan = Scan.running;
        scan_deadline = now + seconds(30);
        if (!radio.start_scan(scan_config))
            scan_done(false);
    }

    void scan_done(bool ok)
    {
        if (scan < Scan.running)
            return;
        const cancelled = scan == Scan.stopping;
        scan = Scan.none;
        // Many beacons can keep a scan from finishing, but what it heard is still enough to join.
        if (!ok && !scan_joining)
            drop_found();
        static if (with_station)
        {
            if (scan_joining)
            {
                choose();
                return drop_found();
            }
        }
        // The results are read while this is reported.
        if (!cancelled)
            report(ok ? WifiEvent.scan_done : WifiEvent.scan_failed);
        drop_found();
    }

    void drop_found()
    {
        free(found);
        found = null;
        found_count = 0;
    }

    bool grow_found()
    {
        enum size_t most = 256;     // anyone nearby can send beacons of networks that do not exist
        if (found.length >= most)
            return false;
        auto more = alloc_array!Found(found.length ? found.length * 2 : 4);
        if (!more)
            return false;
        more[0 .. found.length] = found[];
        free(found);
        found = more;
        return true;
    }

    void record(ref const Bss heard, byte rssi)
    {
        static immutable ubyte[6] any = 0;
        const name = heard.ssid[0 .. heard.ssid_length];
        if (scan_config.ssid.length && name != cast(const(ubyte)[])scan_config.ssid)
            return;
        if (scan_config.bssid != any && scan_config.bssid != heard.bssid)
            return;
        uint slot = found_count;
        foreach (i, ref known; found[0 .. found_count])
        {
            if (known.bss.bssid == heard.bssid)
            {
                slot = cast(uint)i;
                if (!heard.ssid_length || heard.ssid[0] == 0)
                {
                    known.rssi = rssi;
                    return;
                }
                break;
            }
        }
        if (slot == found.length && !grow_found())
        {
            foreach (i, ref known; found)
            {
                if (known.rssi < (slot == found.length ? rssi : found[slot].rssi))
                    slot = cast(uint)i;
            }
            if (slot == found.length)
                return;
        }
        else if (slot == found_count)
            ++found_count;
        found[slot] = Found(heard, rssi);
    }

    size_t scan_results(WifiScanResult[] buffer)
    {
        size_t count;
        foreach (ref known; found[0 .. found_count])
        {
            const heard = &known.bss;
            if (count == buffer.length)
                break;
            WifiScanResult result;
            result.bssid = heard.bssid;
            result.channel = heard.channel;
            result.rssi = known.rssi;
            result.band = index ? WifiBand._5ghz : WifiBand._2_4ghz;
            result.auth = heard.wpa2_psk ? heard.wpa3_psk ? WifiAuth.wpa2_wpa3_psk : WifiAuth.wpa2_psk : heard.wpa3_psk ? WifiAuth.wpa3_psk
                : heard.privacy ? WifiAuth.wpa_psk : WifiAuth.open;
            result.ssid_len = heard.ssid_length;
            result.ssid_buf[0 .. heard.ssid_length] = cast(const(char)[])heard.ssid[0 .. heard.ssid_length];
            buffer[count++] = result;
        }
        return count;
    }
}
