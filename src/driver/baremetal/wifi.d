module driver.baremetal.wifi;

version (wifi_radio):

import driver.wifi_mac;

static if (num_wifi > 0) {

import urt.atomic;
import urt.endian;
import urt.result;
import urt.string.ascii : to_upper;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.console;
import manager.plugin;

import router.iface;
import router.iface.ethernet;
import router.iface.mac;
import router.iface.packet;
import router.iface.wifi;

nothrow @nogc:

// TODO: integrate TX completion/backpressure accounting; see the uRT #258 follow-up in TODO.md.

version (Tiny)
    private enum scan_command = false;
else version (shell)
    private enum scan_command = wifi_supports_scan;
else
    private enum scan_command = false;

static if (wifi_selects_width)
    enum ChannelWidth : ubyte
    {
        auto_,
        _20mhz = 20,
        _40mhz = 40,
        _80mhz = 80,
    }

final class BuiltinWiFi : WiFiInterface
{
nothrow @nogc:

    ~this() {}

    enum bool supports_apsta = wifi_supports_apsta;
    enum bool fewer_aps_beside_sta = supports_apsta && wifi_max_aps > wifi_max_aps_beside_sta;

    enum type_name = "wifi";
    enum path = "/interface/wifi";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!BuiltinWiFi, id, flags);
    }

    static if (num_wifi > 1)
    {
        final ubyte port() const pure
            => _port;
        final const(char)[] port(ubyte value)
        {
            if (value >= num_wifi)
                return "invalid radio port";
            if (_port == value)
                return null;
            _port = value;
            mark_set!(typeof(this), "port")();
            restart();
            return null;
        }
    }

    static if (num_wifi > 1 || wifi_selects_width)
        alias Properties = RadioProperties!();

    final Result drv_transmit(WifiVif vif, const(ubyte)[] data)
    {
        return wifi_tx(_wifi, vif, data);
    }

    final Result drv_get_mac(WifiVif vif, ref ubyte[6] mac)
    {
        return wifi_get_mac(_wifi, vif, mac);
    }

    final Result drv_set_mac(WifiVif vif, ref const MACAddress mac)
    {
        return wifi_set_mac(_wifi, vif, mac.b);
    }

    final bool drv_get_capability(WifiBand requested_band, ref WifiCapability caps)
    {
        if (requested_band != WifiBand.any)
            return wifi_get_capability(_wifi, requested_band, caps);

        bool found;
        ulong best_rate;
        foreach (i; cast(ubyte)WifiBand._2_4ghz .. cast(ubyte)WifiBand.max + 1)
        {
            WifiBand candidate_band = cast(WifiBand)i;
            if (!wifi_band_supported(_wifi.port, candidate_band))
                continue;

            WifiCapability candidate;
            if (!wifi_get_capability(_wifi, candidate_band, candidate))
                continue;

            ulong rate = wifi_phy_max_rate(candidate.phy_mode, candidate.bandwidth, candidate.nss);
            if (!found || rate > best_rate)
            {
                caps = candidate;
                best_rate = rate;
                found = true;
            }
        }
        return found;
    }

    bool sta_started;
    uint sta_connected_seq;
    uint sta_disconnected_seq;
    bool sta_associated;
    uint[wifi_max_aps] ap_started_seq;
    uint[wifi_max_aps] ap_stopped_seq;

    final ref Wifi wifi() pure { return _wifi; }

    static if (scan_command)
    {
        override bool scanning() const
            => _scan_handler !is null;

        override void cancel_scan()
        {
            if (!scanning)
                return;
            wifi_scan_stop(_wifi);
            finish_scan(null, false);
        }

        override bool start_scan(ref const WifiScanConfig cfg, ScanHandler done)
        {
            if (scanning || !running || !wifi_scan_start(_wifi, cfg))
                return false;
            _scan_handler = done;
            return true;
        }
    }

    final const(char)[] would_accept(const(WLANBaseInterface) candidate) const pure
    {
        bool candidate_is_ap = candidate.is_ap;

        size_t ap_count = _num_ap;
        size_t sta_count = _num_client;
        bool already_bound;

        if (candidate_is_ap)
        {
            foreach (ap; bound_aps)
            {
                if (ap is candidate)
                {
                    already_bound = true;
                    break;
                }
            }
        }
        else
            already_bound = bound_sta is candidate;

        if (!already_bound)
        {
            if (candidate_is_ap)
                ++ap_count;
            else
                ++sta_count;
        }

        if (ap_count > wifi_max_aps)
            return too_many_aps;
        if (sta_count > 1)
            return "only one STA per radio";
        if (!supports_apsta && sta_count > 0 && ap_count > 0)
            return "concurrent AP+STA is not supported by this WiFi firmware";
        if (fewer_aps_beside_sta && sta_count > 0 && ap_count > wifi_max_aps_beside_sta)
            return too_many_beside_sta;
        return null;
    }

    static if (wifi_max_aps > 1)
    {
        // Gives an access point the first free interface of the radio. False while that one is still stopping.
        final bool claim_ap(WLANBaseInterface ap, out WifiVif vif)
        {
            size_t slot = wifi_max_aps;
            foreach_reverse (i, a; _aps)
            {
                if (a is null || a is ap)
                    slot = i;
                if (a is ap)
                    break;
            }
            if (slot == wifi_max_aps || _ap_stopping[slot])
                return false;
            _aps[slot] = ap;
            vif = cast(WifiVif)(WifiVif.ap + slot);
            return true;
        }
    }

    override void bind_wlan(WLANBaseInterface wlan, bool remove)
    {
        if (wlan.is_ap)
            _num_ap = cast(ubyte)(_num_ap + (remove ? -1 : 1));
        else
            _num_client = cast(ubyte)(_num_client + (remove ? -1 : 1));
        super.bind_wlan(wlan, remove);
        static if (wifi_max_aps > 1)
        {
            if (remove && wlan.is_ap)
                release_ap(wlan);
        }
    }

    final bool has_sta_bound() const pure
        => _num_client > 0;

    final bool mode_update_pending() const pure
        => _mode_retry_scheduled;

    // a ring from inside the pump lands on the next loop, so a chain of work slices cannot starve scheduled events
    final void request_wifi_pump()
    {
        if (_wifi.is_open && cas(&_wifi_pump_pending, 0u, 1u))
            ring(_pump_doorbell);
    }

protected:
    override bool validate() const
    {
        if (_num_ap > wifi_max_aps || _num_client > 1 || (fewer_aps_beside_sta && _num_ap > wifi_max_aps_beside_sta && _num_client > 0))
            return false;
        if (!supports_apsta && _num_ap > 0 && _num_client > 0)
            return false;
        if (!wifi_band_supported(_port, band))
            return false;
        return super.validate();
    }

    override const(char)[] status_message() const
    {
        if (!wifi_band_supported(_port, band))
            return "band is not supported by this radio";
        if (_num_ap > wifi_max_aps)
            return too_many_aps;
        if (_num_client > 1)
            return "only one STA per radio";
        if (!supports_apsta && _num_ap > 0 && _num_client > 0)
            return "concurrent AP+STA is not supported by this WiFi firmware";
        if (fewer_aps_beside_sta && _num_ap > wifi_max_aps_beside_sta && _num_client > 0)
            return too_many_beside_sta;
        return super.status_message();
    }

    override CompletionStatus startup()
    {
        if (!_wifi.is_open)
        {
            WifiConfig cfg;
            cfg.tx_power = tx_power;
            cfg.channel = super.channel;
            cfg.band = band;
            static if (wifi_selects_width)
                cfg.max_width = prop_read!(BuiltinWiFi, "channel-width");
            static if (wifi_selects_country)
            {
                if (country.length == 2)
                    cfg.country = [cast(ubyte)country[0].to_upper, cast(ubyte)country[1].to_upper];
                else if (country.length)
                    log.warning("country must be two letters");
            }

            if (!wifi_open(_wifi, _port, cfg))
            {
                log.error("WiFi radio init failed");
                return CompletionStatus.error;
            }

            wifi_set_event_callback(_wifi, &wifi_event_dispatch);
            wifi_set_rx_callback(_wifi, &wifi_rx_dispatch);
            _active_radios[_wifi.port] = this;
            wifi_set_ready_callback(&wifi_ready_dispatch);
        }

        if (wifi_failed(_wifi))
        {
            log.error("WiFi radio failed to start");
            return CompletionStatus.error;
        }
        if (wifi_starting(_wifi))
            return CompletionStatus.continue_;

        if (!update_drv_mode())
        {
            log.error("WiFi set mode failed");
            return CompletionStatus.error;
        }

        if (monitor)
            wifi_set_raw_rx_callback(_wifi, &wifi_raw_rx_dispatch);

        WifiCapability caps;
        if (drv_get_capability(band, caps))
            set_phy_capability(caps.phy_mode, caps.bandwidth, caps.nss);
        else
            set_phy_capability(WifiPhyMode.unknown);

        return CompletionStatus.complete;
    }

    void apply_channel(ubyte ch)
    {
        if (!_wifi.is_open || ch == 0)
            return;
        if (wifi_set_channel(_wifi, ch).failed)
            log.warning("WiFi set channel ", ch, " failed");
    }

    override CompletionStatus shutdown()
    {
        static if (scan_command)
            finish_scan(null, false);
        if (_wifi.is_open)
        {
            // wifi_service, which the pump keeps calling, may have to finish what the driver is doing
            wifi_set_event_callback(_wifi, null);
            if (!wifi_stop(_wifi))
                return CompletionStatus.continue_;
        }
        teardown_radio();
        return CompletionStatus.complete;
    }

    override void on_wlan_bind_changed()
    {
        if (!running)
            return;
        schedule_mode_update(getTime());
    }

    static if (wifi_selects_country)
        override void on_country_changed()
        {
            restart();
        }

    override void on_tx_power_changed()
    {
        if (_wifi.is_open)
            wifi_set_tx_power(_wifi, tx_power);
    }

    override void on_monitor_changed(bool enabled)
    {
        if (!running)
            return;
        wifi_set_raw_rx_callback(_wifi, enabled ? &wifi_raw_rx_dispatch : null);
        if (_num_client == 0 && _num_ap == 0)
            schedule_mode_update(getTime());
    }

    override void on_band_changed(WifiBand)
    {
        if (_wifi.is_open)
            restart();
    }

    override void on_channel_changed(ubyte ch)
    {
        if (!_wifi.is_open)
            return;
        if (_num_client > 0)
            return;
        // Going back to automatic means forgetting the last channel, which takes a fresh start.
        if (_num_ap > 0 || ch == 0 || !running)
        {
            restart();
            return;
        }
        apply_channel(ch);
    }

    override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)*)
    {
        scope (exit) packet_free(packet);
        if (packet.type != PacketType.wifi_80211 || !_wifi.is_open)
        {
            add_tx_drop();
            return -1;
        }
        if (wifi_raw_tx(_wifi, cast(const(ubyte)[])packet.data).failed)
        {
            add_tx_drop();
            return -1;
        }
        add_tx_frame(packet.length);
        return 0;
    }

private:
    enum too_many_aps = wifi_max_aps > 1 ? "too many APs for this radio" : "only one AP per radio";
    enum too_many_beside_sta = "too many APs to run beside a STA";

    template RadioProperties()
    {
        static if (num_wifi > 1)
            alias Ports = AliasSeq!(Prop!("port", port));
        else
            alias Ports = AliasSeq!();
        static if (wifi_selects_width)
            alias Widths = AliasSeq!(Elem!("channel-width", ChannelWidth, OnChange!restart, Category!"radio"));
        else
            alias Widths = AliasSeq!();
        alias RadioProperties = AliasSeq!(Ports, Widths);
    }

    Wifi _wifi;
    static if (num_wifi > 1)
        ubyte _port;
    else
        enum ubyte _port = 0;
    static if (wifi_max_aps > 1)
    {
        WLANBaseInterface[wifi_max_aps] _aps;
        bool[wifi_max_aps] _ap_stopping;
    }
    ubyte _num_ap;
    ubyte _num_client;
    bool _mode_update_warned;
    bool _mode_retry_scheduled;
    bool _service_deadline_scheduled;
    static if (scan_command)
        ScanHandler _scan_handler;

    __gshared BuiltinWiFi[num_wifi] _active_radios;
    __gshared ubyte _pump_doorbell;
    shared uint _wifi_pump_pending;

    static if (scan_command)
        void finish_scan(scope const(WifiScanResult)[] results, bool ok)
        {
            auto done = _scan_handler;
            _scan_handler = null;
            if (done !is null)
                done(results, ok);
        }

    Result update_drv_mode()
    {
        // A station may need an access point's interface. One that runs there moves to a lower one as it restarts.
        static if (fewer_aps_beside_sta)
            if (_num_client > 0)
                foreach (ap; _aps[wifi_max_aps_beside_sta .. $])
                    if (ap)
                    {
                        ap.restart();
                        return InternalResult.failed;
                    }
        WifiMode m = WifiMode.none;
        if (_num_client > 0 && _num_ap > 0)
            m = WifiMode.apsta;
        else if (_num_client > 0)
            m = WifiMode.sta;
        else if (_num_ap > 0)
            m = WifiMode.ap;
        else if (monitor)
            m = WifiMode.monitor;
        Result r = wifi_set_mode(_wifi, m);
        if (r && m == WifiMode.monitor && super.channel != 0)
            r = wifi_set_channel(_wifi, super.channel);
        return r;
    }

    void schedule_mode_update(MonoTime when)
    {
        if (!_wifi.is_open)
            return;
        if (_mode_retry_scheduled)
            g_app.cancel(&mode_update_event);
        g_app.schedule(when, &mode_update_event);
        _mode_retry_scheduled = true;
    }

    void mode_update_event(MonoTime)
    {
        _mode_retry_scheduled = false;
        if (!_wifi.is_open || !running)
            return;
        if (!update_drv_mode())
        {
            schedule_mode_update(getTime() + 1.seconds);
            if (!_mode_update_warned)
            {
                _mode_update_warned = true;
                log.warning("WiFi mode change deferred");
            }
            return;
        }
        if (_mode_retry_scheduled)
            return;
        _mode_update_warned = false;
    }

    static if (wifi_max_aps > 1)
    {
        void release_ap(WLANBaseInterface ap)
        {
            foreach (i, ref a; _aps)
            {
                if (a !is ap)
                    continue;
                a = null;
                if (!running)
                    continue;
                _ap_stopping[i] = true;
                if (wifi_ap_stop(_wifi, cast(WifiVif)(WifiVif.ap + i)).failed)
                    restart();
            }
        }
    }

    void teardown_radio()
    {
        if (_service_deadline_scheduled)
        {
            g_app.cancel(&wifi_deadline_event);
            _service_deadline_scheduled = false;
        }
        if (_mode_retry_scheduled)
        {
            g_app.cancel(&mode_update_event);
            _mode_retry_scheduled = false;
        }
        set_active_channel(0);
        if (_wifi.is_open)
        {
            wifi_set_rx_callback(_wifi, null);
            wifi_set_event_callback(_wifi, null);
            _active_radios[_wifi.port] = null;
            // The callback serves every radio, so it goes with the last one.
            bool others;
            foreach (radio; _active_radios)
                others |= radio !is null;
            if (!others)
                wifi_set_ready_callback(null);
            wifi_close(_wifi);
        }
        atomicStore!(MemoryOrder.release)(_wifi_pump_pending, 0u);
        sta_started = false;
        static if (wifi_max_aps > 1)
            _ap_stopping[] = false;
        _mode_update_warned = false;
    }

    static void wifi_ready_dispatch() nothrow @nogc
    {
        foreach (radio; _active_radios)
            if (radio !is null)
                radio.request_wifi_pump_from_ready();
    }

    static void pump_radios(MonoTime)
    {
        foreach (radio; _active_radios)
            if (radio !is null && cas(&radio._wifi_pump_pending, 1u, 0u))
                radio.service_wifi();
    }

    void request_wifi_pump_from_ready()
    {
        if (_wifi.is_open && cas(&_wifi_pump_pending, 0u, 1u))
            ring_from_isr(_pump_doorbell);
    }

    void service_wifi()
    {
        if (!_wifi.is_open)
            return;

        bool pending = wifi_service(_wifi);
        if (_service_deadline_scheduled)
        {
            g_app.cancel(&wifi_deadline_event);
            _service_deadline_scheduled = false;
        }
        MonoTime deadline = wifi_service_deadline(_wifi);
        if (deadline && _wifi.is_open)
        {
            g_app.schedule(deadline, &wifi_deadline_event);
            _service_deadline_scheduled = true;
        }
        if (running && wifi_failed(_wifi))
        {
            log.error("WiFi radio failed; restarting");
            restart();
            return;
        }
        uint event_dropped = wifi_take_event_drops(_wifi);
        if (event_dropped != 0)
        {
            log.error("WiFi deferred event queue dropped ", event_dropped, " event", event_dropped == 1 ? "" : "s");
            restart();
            return;
        }
        uint ethernet_dropped = wifi_take_rx_drops(_wifi);
        uint monitor_dropped = wifi_take_raw_rx_drops(_wifi);
        ulong dropped = cast(ulong)ethernet_dropped + monitor_dropped;
        if (dropped != 0)
        {
            _status.rx_dropped += dropped;
            mark_set!(typeof(this), "rx-dropped")();
            log.warning("WiFi deferred RX queues dropped ", ethernet_dropped, " Ethernet and ", monitor_dropped, " monitor frames");
        }

        ubyte hw_ch = wifi_get_channel(_wifi);
        if (hw_ch != 0)
            set_active_channel(hw_ch);
        if (pending)
            request_wifi_pump();
    }

    void wifi_deadline_event(MonoTime when)
    {
        _service_deadline_scheduled = false;
        service_wifi();
    }

    static void wifi_event_dispatch(Wifi wifi, WifiEvent event, const(void)* data) nothrow @nogc
    {
        if (wifi.port < num_wifi)
            if (auto radio = _active_radios[wifi.port])
                radio.on_wifi_event(event, data);
    }

    static void wifi_rx_dispatch(Wifi wifi, WifiVif vif, const(ubyte)[] data) nothrow @nogc
    {
        if (wifi.port >= num_wifi)
            return;
        auto radio = _active_radios[wifi.port];
        if (radio is null)
            return;
        radio.dispatch_rx(vif, data);
    }

    static void wifi_raw_rx_dispatch(Wifi wifi, const(ubyte)[] frame, byte rssi, ubyte channel) nothrow @nogc
    {
        if (wifi.port >= num_wifi)
            return;
        auto radio = _active_radios[wifi.port];
        if (radio is null || !radio.running)
            return;
        if (frame.length < 10)
        {
            radio.add_rx_drop();
            return;
        }

        StackPacket pkt;
        auto hdr = &pkt.init!Wifi80211(frame);
        // 802.11 is little-endian on the wire (unlike most network protocols).
        hdr.frame_control = littleEndianToNative!ushort(frame[0 .. 2][0 .. 2]);
        // addr1 is always present at offset 4. addr2/3/seq_ctrl only exist on
        // mgmt/data frames (>= 24 bytes). For shorter control frames (ACK/CTS
        // = 10 bytes, RTS = 16 bytes) leave the trailing fields zero.
        hdr.addr1 = MACAddress(frame[4 .. 10]);
        if (frame.length >= 16)
            hdr.addr2 = MACAddress(frame[10 .. 16]);
        if (frame.length >= 24)
        {
            hdr.addr3 = MACAddress(frame[16 .. 22]);
            hdr.seq_ctrl = littleEndianToNative!ushort(frame[22 .. 24][0 .. 2]);
        }
        hdr.rssi = rssi;
        hdr.channel = channel;
        radio.incoming_packet(&pkt.packet);
    }

    void dispatch_rx(WifiVif vif, const(ubyte)[] data)
    {
        if (data.length < 14 || data.length > 1518)
            return;
        static if (wifi_max_aps > 1)
            WLANBaseInterface target = vif == WifiVif.sta ? bound_sta : _aps[vif - WifiVif.ap];
        else
            WLANBaseInterface target = vif == WifiVif.ap ? bound_ap : bound_sta;
        if (target !is null && target.running)
            target.on_radio_rx(data, getTime());
    }

    static size_t ap_slot(const(void)* data) pure
        => wifi_max_aps > 1 && data !is null ? *cast(const(WifiVif)*)data - WifiVif.ap : 0;

    final void on_wifi_event(WifiEvent event, const(void)* data = null)
    {
        final switch (event)
        {
            case WifiEvent.sta_started:         sta_started = true; break;
            case WifiEvent.sta_stopped:
                sta_started = false;
                sta_associated = false;
                ++sta_disconnected_seq;
                break;
            case WifiEvent.sta_start_failed:
                sta_started = false;
                schedule_mode_update(getTime() + 1.seconds);
                break;
            case WifiEvent.sta_connected:
                sta_associated = true;
                ++sta_connected_seq;
                break;
            case WifiEvent.sta_disconnected:
                sta_associated = false;
                ++sta_disconnected_seq;
                break;
            case WifiEvent.ap_started:          ++ap_started_seq[ap_slot(data)]; break;
            case WifiEvent.ap_stopped:
                ++ap_stopped_seq[ap_slot(data)];
                static if (wifi_max_aps > 1)
                    _ap_stopping[ap_slot(data)] = false;
                break;
            case WifiEvent.ap_sta_connected:
                if (data !is null)
                    log.info("STA ", MACAddress((cast(ubyte*)data)[0 .. 6]), " joined AP");
                else
                    log.info("STA joined AP");
                break;
            case WifiEvent.ap_sta_disconnected:
                if (data !is null)
                    log.info("STA ", MACAddress((cast(ubyte*)data)[0 .. 6]), " left AP");
                else
                    log.info("STA left AP");
                break;
            case WifiEvent.scan_failed:
            case WifiEvent.scan_done:
                static if (scan_command)
                {
                    if (!scanning)
                        break;
                    bool ok = event == WifiEvent.scan_done;
                    WifiScanResult[] found;
                    size_t n;
                    while (ok && n == found.length)
                    {
                        free(found);
                        found = alloc_array!WifiScanResult(n ? n * 2 : 32);
                        ok = found !is null;
                        n = ok ? wifi_scan_get_results(_wifi, found) : 0;
                    }
                    finish_scan(found[0 .. n], ok);
                    free(found);
                }
                break;
        }
    }

}


static if (scan_command)
{
    import manager.console.command : CommandCompletionState, CommandState;
    import manager.console.table : Table;
    import urt.mem;
    import urt.mem.temp;
    import urt.meta.enuminfo : enum_key_from_value;

    final class ScanState : CommandState
    {
    nothrow @nogc:

        ~this() {}

        this(Session session, BuiltinWiFi radio)
        {
            super(session);
            _radio = radio;
        }

        bool start()
        {
            WifiScanConfig cfg;
            return _radio.start_scan(cfg, &show);
        }

        override CommandCompletionState update()
        {
            if (!_done && !_radio)
                _done = true;
            return _done ? CommandCompletionState.finished : CommandCompletionState.in_progress;
        }

        override void request_cancel()
        {
            if (_done)
                return;
            _done = true;
            if (_radio)
                _radio.cancel_scan();
        }

    private:
        ObjectRef!BuiltinWiFi _radio;
        bool _done;

        void show(scope const(WifiScanResult)[] results, bool ok)
        {
            if (_done)
                return;
            _done = true;
            if (!ok)
                return session.write_line("scan failed");
            Table table;
            table.add_column("BSSID");
            table.add_column("CH", Table.TextAlign.right);
            table.add_column("SIGNAL", Table.TextAlign.right);
            table.add_column("AUTH");
            table.add_column("SSID");
            foreach (ref result; results)
            {
                table.add_row();
                table.cell(tconcat(MACAddress(result.bssid)));
                table.cell(tconcat(result.channel));
                table.cell(tconcat(result.rssi, " dBm"));
                table.cell(enum_key_from_value!WifiAuth(result.auth));
                table.untrusted_cell(result.ssid);
            }
            table.render_viewport(session, 0, cast(uint)results.length);
        }
    }
}


struct BuiltinWifiModule
{
    mixin DeclareStaticModule!"interface.wifi.builtin";
nothrow @nogc:

    static if (scan_command)
    {
        static CommandState scan(Session session, BuiltinWiFi radio)
        {
            auto state = alloc!ScanState(session, radio);
            if (state.start())
                return state;
            session.write_line("radio is not ready to scan");
            free(state);
            return null;
        }
    }

    static void init()
    {
        static if (wifi_selects_width)
            g_app.register_enum!ChannelWidth();
        g_app.console.register_collection!BuiltinWiFi();
        static if (scan_command)
            g_app.console.register_command!(scan, "scan")("/interface/wifi", null);
        BuiltinWiFi._pump_doorbell = register_doorbell(&BuiltinWiFi.pump_radios, EventPriority.bulk);
    }
}

}
