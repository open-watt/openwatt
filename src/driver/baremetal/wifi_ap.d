module driver.baremetal.wifi_ap;

version (wifi_ap):

import driver.wifi_mac;

static if (num_wifi > 0) {


import manager;
import manager.base;
import manager.collection;
import manager.plugin;

import router.iface;
import router.iface.mac;
import router.iface.wifi;
import router.iface.wifi_ap;

import driver.baremetal.wifi;

nothrow @nogc:


final class BuiltinAp : APInterface
{
nothrow @nogc:

    ~this() {}

    enum type_name = "wifi-ap";
    enum path = "/interface/ap";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!BuiltinAp, id, flags);
    }

    // Properties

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

protected:
    override void on_max_clients_changed(WifiClientCount value)
    {
        auto r = dyn_cast!BuiltinWiFi(radio);
        if (!r || !running || !r.running)
            return;
        if (!wifi_ap_set_max_clients(r.wifi, value, _vif))
            restart();
    }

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
        if (!radio || radio.ap_stopped_seq[_vif - WifiVif.ap] == _last_ap_stopped_seq)
            return;

        _last_ap_stopped_seq = radio.ap_stopped_seq[_vif - WifiVif.ap];
        _status_detail = "AP stopped";
        log.warning("AP '", ssid, "' stopped");
        restart();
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
            _status_detail = "Waiting for AP mode";
            return CompletionStatus.continue_;
        }

        static if (wifi_max_aps > 1)
        {
            if (!_ap_config_sent && !radio.claim_ap(this, _vif))
            {
                _status_detail = "Waiting for an AP to stop";
                return CompletionStatus.continue_;
            }
        }

        CompletionStatus mac_state = sync_mac(radio);
        if (mac_state != CompletionStatus.complete)
            return mac_state;

        if (_ap_config_sent)
        {
            if (radio.ap_started_seq[_vif - WifiVif.ap] != _ap_started_seq_start)
            {
                _last_ap_stopped_seq = radio.ap_stopped_seq[_vif - WifiVif.ap];
                _status_detail = null;
                return CompletionStatus.complete;
            }
            if (radio.ap_stopped_seq[_vif - WifiVif.ap] != _ap_stopped_seq_start)
            {
                _last_ap_stopped_seq = radio.ap_stopped_seq[_vif - WifiVif.ap];
                _status_detail = "AP failed to start";
                log.warning("AP '", ssid, "' failed to start");
                _ap_config_sent = false;
                return CompletionStatus.error;
            }
            return CompletionStatus.continue_;
        }

        WifiApConfig ap_cfg;
        ap_cfg.ssid = ssid;
        ap_cfg.password = get_password();
        final switch (auth)
        {
            case router.iface.wifi_ap.WifiAuth.open:
                ap_cfg.auth = driver.wifi_mac.WifiAuth.open;
                break;
            case router.iface.wifi_ap.WifiAuth.wpa2:
                ap_cfg.auth = driver.wifi_mac.WifiAuth.wpa2_psk;
                break;
            case router.iface.wifi_ap.WifiAuth.wpa3:
                ap_cfg.auth = driver.wifi_mac.WifiAuth.wpa3_psk;
                break;
            case router.iface.wifi_ap.WifiAuth.wpa2_wpa3:
                ap_cfg.auth = driver.wifi_mac.WifiAuth.wpa2_wpa3_psk;
                break;
            case router.iface.wifi_ap.WifiAuth.wpa2_enterprise:
                ap_cfg.auth = driver.wifi_mac.WifiAuth.wpa2_enterprise;
                break;
            case router.iface.wifi_ap.WifiAuth.wpa3_enterprise:
                ap_cfg.auth = driver.wifi_mac.WifiAuth.wpa3_enterprise;
                break;
        }
        ap_cfg.channel = radio.channel != 0 ? radio.channel : radio.active_channel;
        WifiCapability caps;
        const known = radio.drv_get_capability(radio.band, caps);
        static if (wifi_selects_width)
            ap_cfg.bandwidth = caps.bandwidth;
        static if (wifi_ap_follows_sta_channel)
            if (radio.has_sta_bound())
            {
                WifiStaLinkInfo link;
                if (!wifi_get_sta_link_info(radio.wifi, link))
                {
                    _status_detail = "Waiting for STA channel";
                    return CompletionStatus.continue_;
                }
                ap_cfg.channel = radio.active_channel;
                static if (wifi_selects_width)
                    ap_cfg.bandwidth = link.bandwidth;
            }
        ap_cfg.max_clients = max_clients;
        ap_cfg.client_isolation = client_isolation;
        ap_cfg.hidden = hidden;

        _ap_started_seq_start = radio.ap_started_seq[_vif - WifiVif.ap];
        _ap_stopped_seq_start = radio.ap_stopped_seq[_vif - WifiVif.ap];
        _last_ap_stopped_seq = radio.ap_stopped_seq[_vif - WifiVif.ap];

        if (!wifi_ap_configure(radio.wifi, ap_cfg, _vif))
        {
            _status_detail = "AP config rejected by driver";
            log.error("AP config rejected by driver");
            return CompletionStatus.error;
        }

        // the BSS runs whatever the radio's protocol set allows, at the width we just configured
        if (known)
            set_phy_mode(caps.phy_mode, ap_cfg.bandwidth, caps.nss, false);

        _ap_config_sent = true;
        _status_detail = "Starting AP";
        log.info("starting AP '", ssid, "'");

        return CompletionStatus.continue_;
    }

    override CompletionStatus shutdown()
    {
        _ap_config_sent = false;
        _mac_synced = false;
        _mac_pushed = false;
        _status_detail = null;
        return super.shutdown();
    }

protected:
    override const(char)[] apply_mac(ref MACAddress value)
    {
        if (value == MACAddress.init || value.is_multicast)
            return "not a valid unicast hardware address";
        auto r = dyn_cast!BuiltinWiFi(radio);
        if (r && r.running && r.holds(this, _vif) && r.drv_set_mac(_vif, value).failed)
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
        if (radio.drv_get_mac(_vif, hw).failed)
        {
            _status_detail = "Driver would not report its hardware address";
            log.error(_status_detail);
            return CompletionStatus.error;
        }

        if (_assigned_mac != MACAddress.init && _assigned_mac != MACAddress(hw))
        {
            if (_mac_pushed || radio.drv_set_mac(_vif, _assigned_mac).failed)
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
        if (!r.drv_transmit(_vif, frame))
            return -1;
        return 0;
    }

private:

    const(char)[] _status_detail;
    MACAddress _assigned_mac;
    static if (wifi_max_aps > 1)
        WifiVif _vif = WifiVif.ap;
    else
        enum _vif = WifiVif.ap;
    bool _ap_config_sent;
    bool _mac_synced;
    bool _mac_pushed;
    uint _ap_started_seq_start;
    uint _ap_stopped_seq_start;
    uint _last_ap_stopped_seq;
}


struct BuiltinApModule
{
    mixin DeclareStaticModule!"interface.wifi.builtin.ap";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_collection!BuiltinAp();
    }
}

}
