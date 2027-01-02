module driver.linux.wifi_ap;

version (linux):
version (wifi_ap):

import urt.array;
import urt.log;
import urt.mem;
import urt.mem.temp;
import urt.string;
import urt.time;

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

// KernelMirror builds let the kernel own IP; an AP must publish its netdev
// ifindex so the mirror can place the configured address/routes on it.
version (KernelMirror)
    static if (has!"ip_stack")
        import protocol.ip.linux_mirror : mirror_refresh_interface;

import router.iface;
import router.iface.ethernet;
import router.iface.mac;
import router.iface.packet;
import router.iface.wifi;
import router.iface.wifi_ap;

import driver.linux.wifi;
version (WifiApKernel)
    import driver.linux.nl80211_ap;
else
    import driver.linux.hostapd;

nothrow @nogc:


struct LinuxApModule
{
    mixin DeclareStaticModule!"interface.wifi.linux.ap";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_collection!LinuxAP();
        g_wifi_ap_hooks = &ap_hooks;
    }
}


// ---------------------------------------------------------------------------
// APInterface, multi-BSS aware.
//
// Each LinuxAP binds its packet path (RawAdapter) to its own AP-mode VIF:
//   "<adapter>-<ap_name>" created on the radio's wiphy.
// VIFs may not exist at startup() time -- we create them and retry until the
// kernel surfaces them.
//
// Each AP also opens its own hostapd ctrl_iface against /var/run/hostapd/<vif>;
// per-BSS STATUS queries see themselves as ssid[0]/bssid[0]/num_sta[0], so no
// across-BSS index parsing is needed.
// ---------------------------------------------------------------------------

final class LinuxAP : APInterface
{
nothrow @nogc:

    ~this() {}

    enum type_name = "ap";
    enum path = "/interface/ap";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!LinuxAP, id, flags);
    }

    final ubyte running_channel() const pure
        => _running_channel;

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

    override const(char)[] status_message() const
    {
        auto r = dyn_cast!LinuxWifiRadio(radio);
        if (!r)
            return "no radio configured";
        if (ssid.empty)
            return "SSID not set";
        if (!r.running)
            return "Waiting for radio";
        if (auto reason = r.would_accept(this))
            return reason;
        if (!_ap.running && !password_missing())
            return _ap.status_message();
        return super.status_message();
    }

    protected override const(char)[] apply_mac(ref MACAddress value)
    {
        auto vif = current_vif();
        if (vif.length == 0)
            return "wifi interface is unavailable";
        int ifindex = _raw.valid ? _raw.ifindex : cast(int)read_ifindex(vif);
        if (ifindex == 0)
            return "network interface is unavailable";
        int err = netlink_reprogram_link_mac(ifindex, value.b);
        if (err != 0)
        {
            log.error("could not set ", vif, " hardware address: netlink error=", err);
            return "driver rejected hardware address";
        }
        restart();
        return null;
    }

    override CompletionStatus startup()
    {
        auto result = super.startup();
        if (result != CompletionStatus.complete)
            return result;

        auto r = dyn_cast!LinuxWifiRadio(radio);
        if (!r)
            return CompletionStatus.continue_;
        auto vif = current_vif();
        if (vif.length == 0)
            return CompletionStatus.continue_;

        // Every AP gets a sibling AP-mode VIF; the physical adapter stays
        // reserved for the radio/STA side.
        if (read_ifindex(vif) == 0)
        {
            uint wiphy = r.wiphy_index;
            if (wiphy == uint.max || !create_ap_vif(wiphy, vif))
                return CompletionStatus.continue_;
            _created_vif_ifindex = read_ifindex(vif);
        }

        if (!_raw.valid)
        {
            auto rr = _raw.open(vif);
            if (rr.failed)
            {
                if (!_raw_open_failure_logged)
                {
                    log.warning(rr.message);
                    _raw_open_failure_logged = true;
                }
                return CompletionStatus.continue_;
            }
            _raw_open_failure_logged = false;
            apply_configured_mtu();
            refresh_os_state(vif);
            register_fdwatch();

            ubyte[6] hw = void;
            if (_raw.read_mac(vif, hw))
                adopt_mac(MACAddress(hw));
        }

        ubyte ch = r.target_channel();
        WifiBand operating_band = r.band != WifiBand.any ? r.band
            : ch <= 14 ? WifiBand._2_4ghz
            : WifiBand._5ghz;

        version (WifiApKernel)
        {
            if (!_ap.valid)
            {
                auto ro = _ap.open(vif, &_raw);
                if (ro.failed)
                {
                    log.warning(ro.message);
                    return CompletionStatus.continue_;
                }
                fd_watch_changed();
            }

            if (!_ap.running)
            {
                if (!_ap.start(ssid, get_password(), channel_to_freq(ch, operating_band), ch, hidden))
                    return CompletionStatus.continue_;
                _running_channel = ch;
                arm_ap_timer_if_needed();
            }
        }
        else
        {
            // hostapd backend: open its ctrl socket and (re)load a single-BSS
            // config for this netdev. hostapd owns iftype + beaconing.
            if (!_ap.valid)
            {
                auto ro = _ap.open(vif);
                if (ro.failed)
                {
                    log.warning(ro.message);
                    return CompletionStatus.continue_;
                }
            }
            if (!_ap.running || _running_channel != ch)
            {
                if (!_ap.start(ssid, get_password(), auth, ch, r.country, hidden, client_isolation, max_clients))
                    return CompletionStatus.continue_;
                _running_channel = ch;
            }
        }

        // Both backends bring the BSS up non-HT: the kernel path asks for CHAN_WIDTH_20_NOHT and the
        // hostapd config sets hw_mode without ieee80211n, so clients use the legacy mode for the band.
        set_phy_mode(operating_band == WifiBand._2_4ghz ? WifiPhyMode.g : WifiPhyMode.a);

        // The BSS netdev is up; publish its kernel ifindex so the IP mirror
        // places ap0's address/routes on it (addresses added before the AP
        // started won't otherwise re-trigger a push).
        version (KernelMirror)
        {
            set_kernel_ifindex(read_ifindex(vif));
            static if (has!"ip_stack")
                mirror_refresh_interface(this);
        }

        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        unregister_fdwatch();
        cancel_ap_timer();
        _ap.close();
        _raw.close();
        _running_channel = 0;
        if (_created_vif_ifindex != 0)
        {
            delete_vif(_created_vif_ifindex);
            _created_vif_ifindex = 0;
        }
        // Drop our kernel netdev binding and withdraw the mirrored addresses.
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

        version (WifiApKernel)
        {
            // Legacy heartbeat fallback. The real pump is fdwatch -> service_io.
            service_io();
        }
        else
        {
            // hostapd backend: poll STATUS for operational state + channel.
            if (getSysTime() - _last_refresh >= 1.seconds)
            {
                _last_refresh = getSysTime();
                _ap.update();
                if (_ap.channel != 0)
                    r.update_active_channel(_ap.channel);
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

    RawAdapter _raw;
    bool _raw_open_failure_logged;
    SysTime _last_refresh;
    uint _created_vif_ifindex;      // secondary-AP VIF we created (0 = none)
    ubyte _running_channel;
    bool _fdwatch_registered;
    bool _ap_timer_armed;

    version (WifiApKernel)
        Nl80211Ap _ap;
    else
        HostapdAp _ap;

    void apply_configured_mtu()
    {
        if (!mtu_configured)
            return;
        auto vif = current_vif();
        if (vif.length == 0)
            return;
        if (!set_adapter_mtu(vif, actual_mtu))
            log.warning("failed to set MTU ", actual_mtu, " on '", vif, "'");
    }

    void refresh_os_state(const(char)[] vif)
    {
        OSAdapterInfo info;
        if (!query_adapter(vif, info))
            return;
        AdapterChange c = apply_os_adapter_info(this, _status, info);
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
        version (WifiApKernel)
        {
            if (_ap.event_fd >= 0)
                fds ~= pollfd(_ap.event_fd, POLLIN);
        }
    }

    void service_io()
    {
        version (WifiApKernel)
        {
            _ap.pump();
            pump_raw_frames();
            if (_ap.failed)
            {
                restart();
                return;
            }
            arm_ap_timer_if_needed();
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
                if (_ap.consume_eapol(src, data[14 .. $]))
                    continue;
            }

            incoming_ethernet_frame(data, ts, vlan_tci, vlan_tpid);
        }
    }

    version (WifiApKernel)
    {
        void arm_ap_timer_if_needed()
        {
            if (_ap_timer_armed || !_ap.needs_tick())
                return;
            _ap_timer_armed = true;
            g_app.schedule(getTime() + 250.msecs, &ap_timer_event);
        }

        void cancel_ap_timer()
        {
            if (_ap_timer_armed)
            {
                g_app.cancel(&ap_timer_event);
                _ap_timer_armed = false;
            }
        }

        void ap_timer_event(MonoTime)
        {
            _ap_timer_armed = false;
            if (_state != State.running && _state != State.starting)
                return;
            _ap.tick();
            if (_ap.failed)
            {
                restart();
                return;
            }
            arm_ap_timer_if_needed();
        }
    }
    else
    {
        void cancel_ap_timer() {}
    }

    // Returns empty slice if the radio isn't a LinuxWifiRadio or we aren't
    // bound (transitional states; caller should retry).
    const(char)[] current_vif() const
    {
        auto r = dyn_cast!LinuxWifiRadio(radio);
        return r ? r.vif_for(this) : null;
    }
}


private:

immutable WifiApHooks ap_hooks = WifiApHooks(&sync_channel);

void sync_channel(WLANBaseInterface base, ubyte channel)
{
    auto ap = dyn_cast!LinuxAP(base);
    if (ap && ap.running && ap.running_channel != channel)
        ap.restart();
}


unittest
{
    import manager.secret : Secret;

    // There is no radio hardware to start here, so this sets the state that the access point checks.
    static abstract class RadioState : BaseInterface
    {
    nothrow @nogc:

        ~this() {}
        this(CID id)
        {
            super(collection_type_info!LinuxWifiRadio, id);
        }

        static void set(LinuxWifiRadio radio, bool running)
        {
            radio._state = running ? State.running : State.validate;
        }
    }

    auto radio = Collection!LinuxWifiRadio().create("linux-ap-test-radio");
    auto ap = Collection!LinuxAP().create("linux-ap-test");
    auto secret = Collection!Secret().create("linux-ap-test-secret");
    scope(exit)
    {
        RadioState.set(radio, false);
        ap.destroy();
        radio.destroy();
        Collection!BaseInterface().update_all();
        secret.destroy();
    }

    RadioState.set(radio, true);
    ap.radio = radio;
    ap.ssid = "network";
    assert(ap.validate());

    // Without its password a secured access point must stay down, and not start as an open one.
    ap.secret = secret;
    assert(!ap.validate() && ap.status_message() == "secret is not enabled for the wifi service");
    String[1] services = [StringLit!"wifi"];
    secret.services = services[];
    assert(!ap.validate() && ap.status_message() == "secret has no usable password");
    secret.password = "password";
    assert(ap.validate());

    // Taken away again before the access point has started.
    secret.services = services[0 .. 0];
    assert(ap.startup() == CompletionStatus.error && ap.status_message() == "secret is not enabled for the wifi service");
}
