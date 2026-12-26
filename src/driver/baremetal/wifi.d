module driver.baremetal.wifi;

version (wifi_radio):

import urt.driver.wifi;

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

    enum type_name = "wifi";
    enum path = "/interface/wifi";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!BuiltinWiFi, id, flags);
    }

    static if (num_wifi > 1)
    {
        private alias PortProperties = AliasSeq!(Prop!("port", port));

        final ubyte port() const pure
            => _port;
        final void port(ubyte value)
        {
            if (_port == value)
                return;
            _port = value;
            mark_set!(typeof(this), "port")();
            restart();
        }
    }
    else
        private alias PortProperties = AliasSeq!();

    static if (wifi_selects_width)
        private alias WidthProperties = AliasSeq!(Elem!("channel-width", ChannelWidth, OnChange!restart, Category!"radio"));
    else
        private alias WidthProperties = AliasSeq!();

    static if (num_wifi > 1 || wifi_selects_width)
        alias Properties = AliasSeq!(PortProperties, WidthProperties);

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
    uint ap_started_seq;
    uint ap_stopped_seq;

    final ref Wifi wifi() pure { return _wifi; }

    override bool scanning() const
        => _scanning;

    override void cancel_scan()
    {
        if (_wifi.is_open)
            wifi_scan_stop(_wifi);
        _scan_handler = null;
        _scanning = false;
    }

    override bool start_scan(ref const WifiScanConfig cfg, ScanHandler done)
    {
        if (_scanning || !_wifi.is_open)
            return false;
        if (!wifi_scan_start(_wifi, cfg))
            return false;
        _scan_handler = done;
        _scanning = true;
        return true;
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

        if (ap_count > 1)
            return "only one AP per radio";
        if (sta_count > 1)
            return "only one STA per radio";
        if (!supports_apsta && sta_count > 0 && ap_count > 0)
            return "concurrent AP+STA is not supported by this WiFi firmware";
        return null;
    }

    override void bind_wlan(WLANBaseInterface wlan, bool remove)
    {
        if (wlan.is_ap)
            _num_ap = cast(ubyte)(_num_ap + (remove ? -1 : 1));
        else
            _num_client = cast(ubyte)(_num_client + (remove ? -1 : 1));
        super.bind_wlan(wlan, remove);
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
        // The BL808 blob accepts one virtual interface at a time. It exposes
        // two host-side VIF slots, but MM_ADD_IF_CFM returns CO_FAIL for the
        // second VIF in both STA-first and AP-first order.
        if (_num_ap > 1 || _num_client > 1)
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
        if (_num_ap > 1)
            return "only one AP per radio";
        if (_num_client > 1)
            return "only one STA per radio";
        if (!supports_apsta && _num_ap > 0 && _num_client > 0)
            return "concurrent AP+STA is not supported by this WiFi firmware";
        return super.status_message();
    }

    override CompletionStatus startup()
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

        if (!update_drv_mode())
        {
            log.error("WiFi set mode failed");
            teardown_radio();
            return CompletionStatus.error;
        }

        if (monitor)
        {
            wifi_set_raw_rx_callback(_wifi, &wifi_raw_rx_dispatch);
            if (super.channel != 0 && _num_client == 0 && _num_ap == 0)
                apply_channel(super.channel);
        }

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
    {
        override void on_country_changed()
        {
            restart();
        }
    }

    override void on_tx_power_changed()
    {
        if (_wifi.is_open)
            wifi_set_tx_power(_wifi, tx_power);
    }

    override void on_monitor_changed(bool enabled)
    {
        if (!_wifi.is_open)
            return;
        wifi_set_raw_rx_callback(_wifi, enabled ? &wifi_raw_rx_dispatch : null);
        if (_num_client == 0 && _num_ap == 0)
            update_drv_mode();
        if (enabled && super.channel != 0 && _num_client == 0 && _num_ap == 0)
            apply_channel(super.channel);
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
        if (_num_ap > 0 || ch == 0)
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
    Wifi _wifi;
    static if (num_wifi > 1)
        ubyte _port;
    else
        enum ubyte _port = 0;
    ubyte _num_ap;
    ubyte _num_client;
    bool _mode_update_warned;
    bool _mode_retry_scheduled;
    bool _service_deadline_scheduled;
    ScanHandler _scan_handler;
    bool _scanning;

    __gshared BuiltinWiFi[num_wifi] _active_radios;
    __gshared ubyte _pump_doorbell;
    shared uint _wifi_pump_pending;

    Result update_drv_mode()
    {
        WifiMode m = WifiMode.none;
        if (_num_client > 0 && _num_ap > 0)
            m = WifiMode.apsta;
        else if (_num_client > 0)
            m = WifiMode.sta;
        else if (_num_ap > 0)
            m = WifiMode.ap;
        else if (monitor)
            m = WifiMode.monitor;
        return wifi_set_mode(_wifi, m);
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
        WLANBaseInterface target = vif == WifiVif.ap ? bound_ap : bound_sta;
        if (target !is null && target.running)
            target.on_radio_rx(data, getTime());
    }

    final void on_wifi_event(WifiEvent event, const(void)* data = null)
    {
        final switch (event)
        {
            case WifiEvent.sta_started:         sta_started = true; break;
            case WifiEvent.sta_stopped:         sta_started = false; break;
            case WifiEvent.sta_start_failed:
                sta_started = false;
                schedule_mode_update(getTime() + 1.seconds);
                break;
            case WifiEvent.sta_connected:       ++sta_connected_seq; break;
            case WifiEvent.sta_disconnected:    ++sta_disconnected_seq; break;
            case WifiEvent.ap_started:          ++ap_started_seq; break;
            case WifiEvent.ap_stopped:          ++ap_stopped_seq; break;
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
            case WifiEvent.scan_done:
                if (_scanning)
                {
                    _scanning = false;
                    ScanHandler h = _scan_handler;
                    _scan_handler = null;
                    if (h !is null)
                    {
                        WifiScanResult[32] buf = void;
                        size_t n = wifi_scan_get_results(_wifi, buf[]);
                        h(buf[0 .. n], true);
                    }
                }
                break;
        }
    }

}


version (shell)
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
            if (!_done && _radio)
                _radio.cancel_scan();
            _done = true;
        }

    private:
        ObjectRef!BuiltinWiFi _radio;
        bool _done;

        void show(scope const(WifiScanResult)[] results, bool ok)
        {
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
                table.cell(result.ssid);
            }
            table.render_viewport(session, 0, cast(uint)results.length);
        }
    }
}

struct BuiltinWifiModule
{
    mixin DeclareStaticModule!"interface.wifi.builtin";
nothrow @nogc:

    version (shell)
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
        version (shell)
            g_app.console.register_command!(scan, "scan")("/interface/wifi", null);
        BuiltinWiFi._pump_doorbell = register_doorbell(&BuiltinWiFi.pump_radios, EventPriority.bulk);
    }
}

}
