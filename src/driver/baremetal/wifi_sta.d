module driver.baremetal.wifi_sta;

version (wifi_sta):

import urt.driver.wifi;

static if (num_wifi > 0) {

import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.plugin;

import router.iface;
import router.iface.mac;
import router.iface.wifi;
import router.iface.wifi_sta;

import driver.baremetal.wifi;

nothrow @nogc:


final class BuiltinWlan : WLANInterface
{
nothrow @nogc:

    ~this() {}

    enum type_name = "wlan";
    enum path = "/interface/wlan";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!BuiltinWlan, id, flags);
    }

    // Properties

    override MACAddress bssid() const
        => _bssid;

    override int rssi() const
        => _rssi;

    override ubyte signal_quality() const
        => _signal_quality;

    override const(char)[] status_message() const pure
    {
        if (_status_detail.length > 0)
            return _status_detail;
        auto r = dyn_cast!BuiltinWiFi(radio);
        if (!r)
            return "no radio configured";
        if (auto reason = r.would_accept(this))
            return reason;
        return super.status_message();
    }

    override void heartbeat(MonoTime now)
    {
        super.heartbeat(now);

        if (auto radio = dyn_cast!BuiltinWiFi(this.radio))
            refresh_link_info(radio);
        else
            clear_link_info();
    }

protected:
    override bool supports_four_address() const pure
        => wifi_has_four_address;

    override bool validate() const
    {
        if (!super.validate())
            return false;
        auto r = dyn_cast!BuiltinWiFi(radio);
        if (!r)
            return false;
        return r.would_accept(this) is null;
    }

    override void update()
    {
        super.update();

        auto radio = dyn_cast!BuiltinWiFi(this.radio);
        if (radio && radio.sta_disconnected_seq != _last_sta_disconnected_seq)
        {
            _last_sta_disconnected_seq = radio.sta_disconnected_seq;
            auto detail = wifi_sta_status_message(radio.wifi);
            _status_detail = detail.length != 0 ? detail : "Disconnected";
            _next_connect_time = getTime() + 2.seconds;
            log.warning("disconnected from '", ssid, "': ", _status_detail);
            clear_link_info();
            restart();
            return;
        }
    }

    override CompletionStatus startup()
    {
        auto result = super.startup();
        if (result != CompletionStatus.complete)
            return result;

        auto radio = dyn_cast!BuiltinWiFi(this.radio);
        if (!radio)
            return CompletionStatus.error;

        if (radio.mode_update_pending)
        {
            _status_detail = "Waiting for STA mode";
            return CompletionStatus.continue_;
        }
        if (!radio.sta_started)
        {
            _status_detail = "Waiting for STA start";
            return CompletionStatus.continue_;
        }

        CompletionStatus mac_state = sync_mac(radio);
        if (mac_state != CompletionStatus.complete)
            return mac_state;

        if (_connect_initiated)
        {
            if (radio.sta_associated && radio.sta_connected_seq != _connect_sta_connected_seq)
            {
                _last_sta_disconnected_seq = radio.sta_disconnected_seq;
                _status_detail = null;
                return CompletionStatus.complete;
            }
            if (radio.sta_disconnected_seq != _connect_sta_disconnected_seq)
            {
                _last_sta_disconnected_seq = radio.sta_disconnected_seq;
                auto detail = wifi_sta_status_message(radio.wifi);
                _status_detail = detail.length != 0 ? detail : "Association failed";
                _next_connect_time = getTime() + 2.seconds;
                log.warning("failed to connect to '", ssid, "': ", _status_detail);
                _connect_initiated = false;
                return CompletionStatus.continue_;
            }
            return CompletionStatus.continue_;
        }

        auto now = getTime();
        if (_next_connect_time.ticks != 0 && now < _next_connect_time)
            return CompletionStatus.continue_;

        WifiStaConfig sta_cfg;
        sta_cfg.ssid = ssid;
        sta_cfg.password = get_password();
        sta_cfg.band = radio.band;
        if (bssid_filter != MACAddress.init)
            sta_cfg.bssid = bssid_filter.b;
        sta_cfg.four_address = four_address;

        if (!wifi_sta_configure(radio.wifi, sta_cfg))
        {
            auto detail = wifi_sta_status_message(radio.wifi);
            _status_detail = detail.length != 0 ? detail : "STA config rejected by driver";
            log.error(_status_detail);
            return CompletionStatus.error;
        }

        _connect_sta_connected_seq = radio.sta_connected_seq;
        _connect_sta_disconnected_seq = radio.sta_disconnected_seq;
        _last_sta_disconnected_seq = radio.sta_disconnected_seq;

        if (!wifi_sta_connect(radio.wifi))
        {
            _status_detail = "Connect request rejected by driver";
            log.error("STA connect rejected by driver");
            return CompletionStatus.error;
        }
        radio.request_wifi_pump();

        _connect_initiated = true;
        _status_detail = "Connecting";
        log.info("connecting to '", ssid, "'");

        return CompletionStatus.continue_;
    }

    override void online()
    {
        super.online();

        // the link rate is cleared by going offline; heartbeat is up to a second away, so stamp it now
        if (auto radio = dyn_cast!BuiltinWiFi(this.radio))
            refresh_link_info(radio);
    }

    override CompletionStatus shutdown()
    {
        auto radio = dyn_cast!BuiltinWiFi(this.radio);
        if (_connect_initiated && radio)
            wifi_sta_disconnect(radio.wifi);
        _connect_initiated = false;
        _mac_synced = false;
        _mac_pushed = false;
        clear_link_info();
        if (_state != State.failure)
            _status_detail = null;
        return super.shutdown();
    }

protected:
    override const(char)[] apply_mac(ref MACAddress value)
    {
        if (value == MACAddress.init || value.is_multicast)
            return "not a valid unicast hardware address";
        auto r = dyn_cast!BuiltinWiFi(radio);
        if (r && r.running && r.drv_set_mac(WifiVif.sta, value).failed)
            return "hardware address rejected by driver";
        _assigned_mac = value;
        _mac_pushed = false;
        restart();
        return null;
    }

    // ESP32 latches the vif address when it starts, so sync it before configuration.
    final CompletionStatus sync_mac(BuiltinWiFi radio)
    {
        if (_mac_synced)
            return CompletionStatus.complete;

        ubyte[6] hw = void;
        if (radio.drv_get_mac(WifiVif.sta, hw).failed)
        {
            _status_detail = "Driver would not report its hardware address";
            log.error(_status_detail);
            return CompletionStatus.error;
        }

        if (_assigned_mac != MACAddress.init && _assigned_mac != MACAddress(hw))
        {
            if (_mac_pushed || radio.drv_set_mac(WifiVif.sta, _assigned_mac).failed)
            {
                _status_detail = "Hardware address rejected by driver";
                log.error(_status_detail);
                return CompletionStatus.error;
            }
            _mac_pushed = true;
            _status_detail = "Applying hardware address";
            return CompletionStatus.continue_;
        }

        adopt_mac(MACAddress(hw));
        _mac_synced = true;
        return CompletionStatus.complete;
    }

    override int wire_send(const(ubyte)[] frame)
    {
        auto r = dyn_cast!BuiltinWiFi(radio);
        if (!r || !r.running || frame.length == 0)
            return -1;
        if (!r.drv_transmit(WifiVif.sta, frame))
            return -1;
        return 0;
    }

private:

    const(char)[] _status_detail;
    MACAddress _bssid;
    MACAddress _assigned_mac;
    int _rssi;
    ubyte _signal_quality;
    bool _connect_initiated;
    bool _mac_synced;
    bool _mac_pushed;
    uint _connect_sta_connected_seq;
    uint _connect_sta_disconnected_seq;
    uint _last_sta_disconnected_seq;
    MonoTime _next_connect_time;

    void refresh_link_info(BuiltinWiFi radio)
    {
        WifiStaLinkInfo info;
        if (!wifi_get_sta_link_info(radio.wifi, info))
        {
            clear_link_info();
            return;
        }

        // A driver that cannot read the live rate names the PHY instead, so that direction reports the
        // mode's peak rather than the attenuated rate. An unnamed PHY gives 0, which reads as unknown.
        const ulong peak = wifi_phy_max_rate(info.phy_mode, info.bandwidth, info.nss, info.short_gi);
        set_link_speed(info.tx_bitrate ? ulong(info.tx_bitrate) * 1000 : peak, info.rx_bitrate ? ulong(info.rx_bitrate) * 1000 : peak);
        set_phy_mode(info.phy_mode, info.bandwidth, info.nss, info.short_gi);

        MACAddress bssid = MACAddress(info.bssid);
        int rssi = info.rssi;
        ubyte quality = rssi_to_quality(rssi);
        if (_bssid == bssid && _rssi == rssi && _signal_quality == quality)
            return;

        _bssid = bssid;
        _rssi = rssi;
        _signal_quality = quality;
        mark_set!(typeof(this), [ "bssid", "rssi", "signal-quality" ])();
    }

    void clear_link_info()
    {
        set_link_speed(0);
        set_phy_mode(WifiPhyMode.unknown);

        if (_bssid == MACAddress.init && _rssi == 0 && _signal_quality == 0)
            return;

        _bssid = MACAddress.init;
        _rssi = 0;
        _signal_quality = 0;
        mark_set!(typeof(this), [ "bssid", "rssi", "signal-quality" ])();
    }

    static ubyte rssi_to_quality(int value) pure
    {
        if (value >= -50)
            return 100;
        if (value <= -100)
            return 0;
        return cast(ubyte)(2 * (value + 100));
    }
}


struct BuiltinWlanModule
{
    mixin DeclareStaticModule!"interface.wifi.builtin.sta";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_collection!BuiltinWlan();
    }
}

}
