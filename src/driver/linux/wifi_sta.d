module driver.linux.wifi_sta;

version (linux):
version (wifi_sta):

import urt.array;
import urt.log;
import urt.mem;
import urt.mem.temp;
import urt.string;
import urt.time;

import urt.driver.wifi : WifiScanResult, WifiScanConfig, WifiBand, WifiStaLinkInfo, DrvWifiAuth = WifiAuth;

import manager;
import manager.collection;
import manager.features : has;
import manager.console;
import manager.plugin;

import driver.linux.netlink;
import driver.linux.netlink_write;
import driver.linux.nl80211;
import driver.linux.sysfs;
import driver.linux.fdwatch;

import driver.linux.raw : RawAdapter, PACKET_OUTGOING;
import urt.internal.sys.posix : pollfd, POLLIN;

version (KernelMirror)
    static if (has!"ip_stack")
        import protocol.ip.linux_mirror : mirror_refresh_interface;

import router.iface;
import router.iface.ethernet;
import router.iface.mac;
import router.iface.packet;
import router.iface.wifi;
import router.iface.wifi_sta;

import driver.linux.wifi;
version (WifiStaKernel)
    import driver.linux.nl80211_sta;
else
    import driver.linux.wpa_supplicant;

nothrow @nogc:


struct LinuxWlanModule
{
    mixin DeclareStaticModule!"interface.wifi.linux.sta";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_collection!LinuxWlan();
        g_wifi_sta_hooks = &sta_hooks;
    }
}


final class LinuxWlan : WLANInterface
{
nothrow @nogc:

    ~this() {}

    enum type_name = "wlan";
    enum path = "/interface/wlan";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!LinuxWlan, id, flags);
    }

    // Active link state comes from the nl80211 session + in-process supplicant
    // (driver.linux.nl80211_sta). The configured SSID lives in the base; we
    // kick off the connect flow with it on startup.

    override MACAddress bssid() const
        => _sta.bssid;

    override int rssi() const
        => _sta.rssi;

    override ubyte signal_quality() const
        => _sta.signal_quality;

    final bool associated() const
        => _sta.connected;

    version (WifiStaDaemon)
    override const(char)[] ssid() const pure
        => _sta.active_ssid;

    override const(char)[] status_message() const
    {
        auto r = dyn_cast!LinuxWifiRadio(radio);
        if (!r)
            return "no radio configured";
        if (super.ssid.empty)
            return "SSID not set";
        if (!r.running)
            return "Waiting for radio";
        if (auto reason = r.would_accept(this))
            return reason;
        version (WifiStaKernel)
        {
            if (_scan_inflight)
                return "scanning";
            if (_scan_retry_armed)
                return "waiting to rescan";
        }
        if (!_sta.valid)
            return super.status_message();
        return _sta.status_message();
    }

protected:

    override bool validate() const
    {
        if (!super.validate())
            return false;
        auto r = dyn_cast!LinuxWifiRadio(radio);
        if (!r || !r.running)
            return false;
        if (r.would_accept(this) !is null)
            return false;
        return true;
    }

    override CompletionStatus startup()
    {
        auto result = super.startup();
        if (result != CompletionStatus.complete)
            return result;

        auto r = dyn_cast!LinuxWifiRadio(radio);
        if (!r)
            return CompletionStatus.error;

        if (!_raw.valid)
        {
            auto rr = _raw.open(r.netdev);
            if (rr.failed)
            {
                log.error(rr.message);
                return CompletionStatus.error;
            }
            apply_configured_mtu();
            refresh_os_state();
            register_fdwatch();

            // The AP bridges only the address that associated, so the station must
            // wear the netdev's own address rather than a synthesised one.
            ubyte[6] hw = void;
            if (_raw.read_mac(r.netdev, hw))
                adopt_mac(MACAddress(hw));
            // once per start cycle: resolve_nl80211 is a blocking round trip and startup() re-runs
            // every frame until the association completes
            open_link_socket();
        }

        // Publish the netdev ifindex so the IP mirror can place an address on it
        // -- e.g. a dhcp-client lease bound to this STA (the lease address is a
        // dynamic IPAddress created after we're up, so it must resolve then).
        version (KernelMirror)
        {
            if (kernel_ifindex() == 0)
            {
                set_kernel_ifindex(read_ifindex(r.netdev));
                static if (has!"ip_stack")
                    mirror_refresh_interface(this);
            }
        }

        version (WifiStaKernel)
        {
            // Open the nl80211 STA session; update() then scans and connects to
            // the matching BSS (a concrete BSS lets cfg80211 install keys).
            if (!_sta.valid)
            {
                auto rs = _sta.open(r.netdev, &_raw);
                if (rs.failed)
                {
                    log.error(rs.message);
                    return CompletionStatus.error;
                }
                fd_watch_changed();
            }
            service_io();
            if (_sta.connected)
                return CompletionStatus.complete;
            if (_sta.failed)
                return CompletionStatus.error;
            ensure_scan_started();
            return CompletionStatus.continue_;
        }
        else
        {
            // Open the wpa_supplicant ctrl socket, push the configured network,
            // and wait until it reports an association before going Running.
            if (!_sta.valid)
            {
                auto rs = _sta.open(r.netdev);
                if (rs.failed)
                {
                    log.error(rs.message);
                    return CompletionStatus.error;
                }
                if (super.ssid.length > 0)
                    _sta.set_network(super.ssid, get_password());
            }
            _sta.update();
            return _sta.connected ? CompletionStatus.complete : CompletionStatus.continue_;
        }
    }

    override void online()
    {
        super.online();

        // the link rate was cleared by going offline; the periodic poll is up to a second away
        refresh_link_rate();
    }

    override CompletionStatus shutdown()
    {
        version (WifiStaKernel)
        {
            if (_scan_inflight)
            {
                if (auto r = dyn_cast!LinuxWifiRadio(radio))
                    r.cancel_scan();
                _scan_inflight = false;
            }
            cancel_scan_retry();
        }
        unregister_fdwatch();
        close_link_socket();
        _sta.close();
        _raw.close();
        version (WifiStaKernel)
        {
            if (auto r = dyn_cast!LinuxWifiRadio(radio))
                r.clear_active_sta_channel();
        }
        // Drop our kernel netdev binding and withdraw any mirrored addresses.
        version (KernelMirror)
        {
            if (kernel_ifindex() != 0)
            {
                set_kernel_ifindex(0);
                static if (has!"ip_stack")
                    mirror_refresh_interface(this);
            }
        }
        return super.shutdown();
    }

    override void update()
    {
        super.update();

        auto r = dyn_cast!LinuxWifiRadio(radio);
        if (!r)
            return;

        version (WifiStaKernel)
        {
            // Legacy heartbeat fallback. The real pump is fdwatch -> service_io.
            service_io();
        }
        else
        {
            SysTime now = getSysTime();
            // Daemon backend: poll wpa_supplicant; bounce the interface if the
            // association drops so startup re-runs the connect.
            if (now - _last_refresh >= 1.seconds)
            {
                _last_refresh = now;
                _sta.update();
                ubyte ch = freq_to_channel(_sta.freq);
                if (_sta.connected && ch != 0)
                    r.update_active_channel(ch);
                mark_set!(typeof(this), [ "ssid", "bssid", "rssi", "signal-quality" ])();
                write_status();
                if (!_sta.connected)
                {
                    restart();
                    return;
                }
                refresh_link_rate();
            }
            pump_raw_frames();
        }
    }

    override int wire_send(const(ubyte)[] frame)
        => _raw.send(frame) ? 0 : -1;

    override void on_mtu_changed()
    {
        apply_configured_mtu();
    }

private:
    protected override const(char)[] apply_mac(ref MACAddress value)
    {
        auto r = dyn_cast!LinuxWifiRadio(radio);
        if (!r)
            return "wifi radio is unavailable";
        int ifindex = _raw.valid ? _raw.ifindex : netlink_ifindex(r.netdev);
        if (ifindex == 0)
            return "network interface is unavailable";
        int err = netlink_reprogram_link_mac(ifindex, value.b);
        if (err != 0)
        {
            log.error("could not set ", r.netdev, " hardware address: netlink error=", err);
            return "driver rejected hardware address";
        }
        restart();
        return null;
    }

    RawAdapter _raw;
    SysTime _last_refresh;
    MonoTime _last_rate_poll;
    int _link_fd = -1;      // GET_STATION command socket, independent of whoever runs the supplicant
    ushort _link_family;
    bool _fdwatch_registered;

    version (WifiStaKernel)
    {
        Nl80211Sta _sta;
        bool _scan_inflight;
        bool _scan_retry_armed;
    }
    else
    {
        WpaSupplicantSta _sta;
    }

    void apply_configured_mtu()
    {
        if (!mtu_configured)
            return;
        auto r = dyn_cast!LinuxWifiRadio(radio);
        if (!r)
            return;
        if (!set_adapter_mtu(r.netdev, actual_mtu))
            log.warning("failed to set MTU ", actual_mtu, " on '", r.netdev, "'");
    }

    void refresh_os_state()
    {
        auto r = dyn_cast!LinuxWifiRadio(radio);
        if (!r)
            return;
        OSAdapterInfo info;
        if (!query_adapter(r.netdev, info))
            return;
        // note the sysfs path carries no link speed: /sys/class/net/<if>/speed is an ethtool field
        // that wireless drivers leave at -1 or stale. refresh_link_rate() owns the rate here.
        AdapterChange c = apply_os_adapter_info(this, _status, info);
    }

    void open_link_socket()
    {
        if (_link_fd >= 0)
            return;
        _link_fd = nl_open_socket(false);
        if (_link_fd < 0)
            return;
        uint scan_grp, mlme_grp;
        if (!resolve_nl80211(_link_fd, _link_family, scan_grp, mlme_grp))
            nl_close(_link_fd);
    }

    void close_link_socket()
    {
        nl_close(_link_fd);
        _link_family = 0;
        _last_rate_poll = MonoTime.init;
    }

    // Poll the negotiated PHY rate. Throttled to 1Hz because the kernel STA backend drives
    // refresh_connected_state() from a packet-driven service_io, and this is a netlink round trip.
    void refresh_link_rate()
    {
        if (_link_fd < 0 || _link_family == 0 || !_raw.valid)
            return;
        MonoTime now = getTime();
        if (now - _last_rate_poll < 1.seconds)
            return;
        _last_rate_poll = now;

        MACAddress peer = _sta.bssid;
        if (!peer)
            return;

        auto r = dyn_cast!LinuxWifiRadio(radio);
        WifiBand link_band = _sta.freq != 0 ? band_for_freq(_sta.freq)
            : r ? r.band
            : WifiBand.any;
        WifiStaLinkInfo link;
        if (!query_sta_link_info(_link_fd, _link_family, uint(_raw.ifindex), peer.b, link_band, link))
            return;

        ulong tx = ulong(link.tx_bitrate) * 1000;
        ulong rx = ulong(link.rx_bitrate) * 1000;
        if (tx == 0 || rx == 0)
        {
            // Driver named the PHY but not the rate: the mode's ceiling beats reporting nothing.
            ulong peak = wifi_phy_max_rate(link.phy_mode, link.bandwidth, link.nss, link.short_gi);
            if (tx == 0)
                tx = peak;
            if (rx == 0)
                rx = peak;
        }
        set_link_speed(tx, rx);
        set_phy_mode(link.phy_mode, link.bandwidth, link.nss, link.short_gi);
    }

    void register_fdwatch()
    {
        if (!_fdwatch_registered && add_fd_watcher(&service_io, &collect_fds))
        {
            _fdwatch_registered = true;
            fd_watch_changed();
        }
    }

    void unregister_fdwatch()
    {
        if (_fdwatch_registered)
        {
            remove_fd_watcher(&service_io);
            _fdwatch_registered = false;
            fd_watch_changed();
        }
    }

    void collect_fds(ref Array!pollfd fds)
    {
        if (_raw.valid)
            fds ~= pollfd(_raw.fd, POLLIN);
        version (WifiStaKernel)
        {
            if (_sta.event_fd >= 0)
                fds ~= pollfd(_sta.event_fd, POLLIN);
        }
    }

    void service_io()
    {
        version (WifiStaKernel)
        {
            bool was_connected = _sta.connected;
            _sta.pump();
            pump_raw_frames();

            if (_sta.connected)
            {
                refresh_connected_state();
                if (!was_connected)
                    post_progress_event();
            }
            else if (_sta.failed)
            {
                post_progress_event();
            }
            else if (_sta.disconnected)
            {
                if (auto r = dyn_cast!LinuxWifiRadio(radio))
                    r.clear_active_sta_channel();
                restart();
            }
        }
        else
            pump_raw_frames();
    }

    void pump_raw_frames()
    {
        const(ubyte)[] data;
        uint wire_len;
        MonoTime ts;
        ubyte pkttype;
        ushort vlan_tci;
        ushort vlan_tpid;

        while (true)
        {
            int res = _raw.poll_ll(data, wire_len, ts, pkttype, vlan_tci, vlan_tpid);
            if (res <= 0)
                break;

            if (data.length < wire_len)
            {
                add_rx_drop();
                continue;
            }

            if (vlan_tpid == 0 && data.length >= 14 && data[12] == 0x88 && data[13] == 0x8e)
            {
                if (pkttype == PACKET_OUTGOING)
                    continue;
                ubyte[6] src = data[6 .. 12];
                if (_sta.consume_eapol(src, data[14 .. $]))
                    continue;
            }

            incoming_ethernet_frame(data, ts, vlan_tci, vlan_tpid);
        }
    }

    version (WifiStaKernel)
    {
        void refresh_connected_state()
        {
            _sta.refresh_signal();
            refresh_link_rate();
            ubyte ch = freq_to_channel(_sta.freq);
            if (ch != 0)
            {
                if (auto r = dyn_cast!LinuxWifiRadio(radio))
                    r.update_active_channel(ch);
            }
            mark_set!(typeof(this), [ "bssid", "rssi", "signal-quality" ])();
            write_status();
        }

        void ensure_scan_started()
        {
            if (!_sta.idle || _scan_inflight || super.ssid.length == 0)
                return;
            auto r = dyn_cast!LinuxWifiRadio(radio);
            if (!r || r.scanning)
            {
                schedule_scan_retry(1.seconds);
                return;
            }
            WifiScanConfig sc;
            sc.ssid = super.ssid;
            sc.band = r.band;
            if (r.start_scan(sc, &on_scan_done))
            {
                _scan_inflight = true;
                write_status();
            }
            else
                schedule_scan_retry(2.seconds);
        }

        void schedule_scan_retry(Duration delay)
        {
            if (_scan_retry_armed)
                return;
            _scan_retry_armed = true;
            g_app.schedule(getTime() + delay, &scan_retry_event);
            write_status();
        }

        void cancel_scan_retry()
        {
            if (_scan_retry_armed)
            {
                g_app.cancel(&scan_retry_event);
                _scan_retry_armed = false;
            }
        }

        void scan_retry_event(MonoTime)
        {
            _scan_retry_armed = false;
            if (_state == State.starting || _state == State.running)
                ensure_scan_started();
        }

        void post_progress_event()
        {
            g_app.post_event(&progress_event, getTime(), EventPriority.control);
        }

        void progress_event(MonoTime)
        {
            if (_state == State.starting)
            {
                if (_sta.connected)
                    set_state(State.running);
                else if (_sta.failed)
                    set_state(State.failure);
                else
                    write_status();
            }
        }

        // Scan completed: pick the strongest BSS for our SSID and connect to it.
        void on_scan_done(scope const(WifiScanResult)[] results, bool ok)
        {
            _scan_inflight = false;
            if (!ok)
            {
                schedule_scan_retry(2.seconds);
                return;
            }
            auto r = dyn_cast!LinuxWifiRadio(radio);
            WifiBand want = r ? r.band : WifiBand.any;
            const(WifiScanResult)* best;
            foreach (ref res; results)
            {
                if (res.ssid != super.ssid)
                    continue;
                if (want != WifiBand.any && res.band != want)
                    continue;
                if (best is null || res.rssi > best.rssi)
                    best = &res;
            }
            if (best is null)
            {
                log.warning("ssid '", super.ssid, "' not found in scan");
                schedule_scan_retry(3.seconds);
                return;
            }
            if (!_sta.connect(super.ssid, get_password(), best.bssid, channel_to_freq(best.channel, best.band)))
                post_progress_event();
            write_status();
        }
    }
}


private:

immutable WifiStaHooks sta_hooks = WifiStaHooks(&pair, &unpair, &name_taken, &associated);

void pair(LinuxWifiRadio radio)
{
    const(char)[] name = radio.name[];
    if (name.length > 6 && name[$ - 6 .. $] == "-radio")
        name = name[0 .. $ - 6];
    if (Collection!LinuxWlan().get(name))
        return;
    auto wlan = Collection!LinuxWlan().create(name, ObjectFlags.dynamic);
    wlan.radio = radio;
}

void unpair(LinuxWifiRadio radio)
{
    Array!LinuxWlan paired;
    foreach (w; Collection!LinuxWlan().values)
        if ((w.flags & ObjectFlags.dynamic) && dyn_cast!LinuxWifiRadio(w.radio) is radio)
            paired ~= w;
    foreach (w; paired[])
        w.destroy();
}

bool name_taken(const(char)[] name)
    => Collection!LinuxWlan().get(name) !is null;

bool associated(const(WLANBaseInterface) sta)
{
    auto wlan = dyn_cast!LinuxWlan(sta);
    return wlan !is null && wlan.associated;
}
