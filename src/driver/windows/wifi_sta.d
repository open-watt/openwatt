module driver.windows.wifi_sta;

version (Windows):
version (wifi_sta):

import urt.array;
import urt.mem;
import urt.mem.temp;
import urt.string;
import urt.time;

import manager;
import manager.collection;
import manager.console;
import manager.plugin;

import driver.windows.iphlpapi;
import driver.windows.pcap;
import driver.windows.wlanapi;

import router.iface;
import router.iface.ethernet;
import router.iface.mac;
import router.iface.packet;
import router.iface.wifi;
import router.iface.wifi_sta;

import driver.windows.wifi;

nothrow @nogc:


struct WindowsWlanModule
{
    mixin DeclareStaticModule!"wifi.windows.sta";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_collection!WindowsWlan();
        g_wifi_pairing = &pairing;
        foreach (r; Collection!WindowsWifiRadio().values)
            pair(r);
    }
}


final class WindowsWlan : WLANInterface
{
nothrow @nogc:

    ~this() {}

    enum type_name = "wlan";
    enum path = "/interface/wlan";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!WindowsWlan, id, flags);
    }

    // Properties

    override const(char)[] ssid() const pure
        => _current_ssid[];

    override MACAddress bssid() const
        => _current_bssid;

    override int rssi() const
        => _current_rssi;

    override ubyte signal_quality() const
        => _signal_quality;

    override const(char)[] status_message() const
    {
        if (!is_os_connected)
        {
            final switch (_state) with (WLAN_INTERFACE_STATE)
            {
                case not_ready:             return "not-ready";
                case connected:             break;
                case ad_hoc_network_formed: return "ad-hoc";
                case disconnecting:         return "disconnecting";
                case disconnected:          return "disconnected";
                case associating:           return "associating";
                case discovering:           return "discovering";
                case authenticating:        return "authenticating";
            }
        }
        return super.status_message();
    }

protected:

    override bool validate() const
        => radio !is null;

    override CompletionStatus startup()
    {
        auto result = super.startup();
        if (result != CompletionStatus.complete)
            return result;

        auto r = dyn_cast!WindowsWifiRadio(radio);
        if (_pcap.handle is null && !_pcap.open(r.adapter))
            return CompletionStatus.error;

        refresh_state();
        if (!is_os_connected)
            return CompletionStatus.continue_;

        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        _pcap.close();
        set_kernel_ifindex(0);
        clear_os_state();
        return super.shutdown();
    }

    override void update()
    {
        super.update();

        SysTime now = getSysTime();
        if (now - _last_refresh >= 1.seconds)
        {
            _last_refresh = now;
            refresh_state();
            if (!is_os_connected)
            {
                restart();
                return;
            }
        }

        const(ubyte)[] data;
        uint wire_len;
        MonoTime ts;

        while (true)
        {
            int res = _pcap.poll(data, wire_len, ts);
            if (res == 0)
                break;
            if (res < 0)
                break;

            if (data.length < wire_len)
            {
                add_rx_drop();
                continue;
            }

            incoming_ethernet_frame(data, ts);
        }
    }

    // TODO: ssid setter override that calls WlanConnect via the radio's handle.

    override int wire_send(const(ubyte)[] frame)
        => _pcap.send(frame) ? 0 : -1;

private:
    PcapAdapter _pcap;

    SysTime _last_refresh;
    String _current_ssid;
    MACAddress _current_bssid;
    int _current_rssi;          // dBm
    ubyte _signal_quality;       // 0..100
    WLAN_INTERFACE_STATE _state = WLAN_INTERFACE_STATE.not_ready;

    bool is_os_connected() const pure
        => _state == WLAN_INTERFACE_STATE.connected;

    void clear_os_state()
    {
        _state = WLAN_INTERFACE_STATE.not_ready;
        _current_ssid = null;
        _current_bssid = MACAddress();
        _current_rssi = 0;
        _signal_quality = 0;
    }

    void refresh_state()
    {
        auto r = dyn_cast!WindowsWifiRadio(radio);
        if (!r)
        {
            clear_os_state();
            return;
        }

        WLAN_CONNECTION_ATTRIBUTES attrs;
        if (!r.wlan_client.query_current_connection(r.guid, attrs))
        {
            _state = WLAN_INTERFACE_STATE.disconnected;
            _current_ssid = null;
            _current_bssid = MACAddress();
            _current_rssi = 0;
            _signal_quality = 0;
            set_link_speed(0);
            set_phy_mode(WifiPhyMode.unknown);
            mark_set!(typeof(this), [ "ssid", "bssid", "rssi", "signal-quality" ])();
            write_status();
        }
        else
        {
            _state = attrs.isState;

            ref ssid_attr = attrs.wlanAssociationAttributes.dot11Ssid;
            const(char)[] ssid_str = cast(const(char)[])ssid_attr.ucSSID[0 .. ssid_attr.uSSIDLength];
            if (_current_ssid[] != ssid_str)
                _current_ssid = ssid_str.make_string();

            const(ubyte)[6] b = attrs.wlanAssociationAttributes.dot11Bssid;
            _current_bssid = MACAddress(b[0], b[1], b[2], b[3], b[4], b[5]);
            _signal_quality = cast(ubyte)attrs.wlanAssociationAttributes.wlanSignalQuality;

            int rssi;
            if (r.wlan_client.query_rssi(r.guid, rssi))
                _current_rssi = rssi;

            mark_set!(typeof(this), [ "ssid", "bssid", "rssi", "signal-quality" ])();
            write_status();

            // Rates are kbit/s, and 0 means the miniport didn't report one. No wifi_phy_max_rate
            // fallback: the association names the PHY but carries neither bandwidth nor stream count,
            // so the only rate we could compute is the 20MHz single-stream one, several times under
            // any MIMO link.
            ref assoc = attrs.wlanAssociationAttributes;
            set_link_speed(ulong(assoc.ulTxRate) * 1000, ulong(assoc.ulRxRate) * 1000);

            // width and stream count aren't in the association, so the mode goes out on its own
            set_phy_mode(to_phy_mode(assoc.dot11PhyType));
        }

        OSAdapterInfo info;
        if (!query_adapter(r.adapter, info))
            return;
        set_kernel_ifindex(int(info.if_index), int(info.if_index6));
        if (info.mac != MACAddress())
            adopt_mac(info.mac);
        // note the sysfs/iphlpapi path carries no link speed: iphlpapi's figure is fabricated for a
        // native 802.11 miniport (an Intel AC 3168 reports a flat 120Mb/s while disassociated), so the
        // association rate set above stands
        AdapterChange c = apply_os_adapter_info(this, _status, info);
        if (c & AdapterChange.connected) mark_set!(typeof(this), "connected")();
    }

    protected override const(char)[] apply_mac(ref MACAddress value)
    {
        // TODO: reprogramming a windows adapter address is a registry write plus a
        // device restart, not an ioctl; until that lands the station cannot honour it.
        assert(false, "TODO");
        return "setting the hardware address is not supported";
    }
}


private:

immutable WifiPairingHooks pairing = WifiPairingHooks(&pair, &unpair, &name_taken);

void pair(WindowsWifiRadio radio)
{
    const(char)[] name = radio.name[];
    if (name.length > 6 && name[$ - 6 .. $] == "-radio")
        name = name[0 .. $ - 6];
    if (Collection!WindowsWlan().get(name))
        return;
    auto wlan = Collection!WindowsWlan().create(name);
    wlan.radio = radio;
}

void unpair(WindowsWifiRadio radio)
{
    Array!WindowsWlan paired;
    foreach (w; Collection!WindowsWlan().values)
        if (dyn_cast!WindowsWifiRadio(w.radio) is radio)
            paired ~= w;
    foreach (w; paired[])
        Collection!WindowsWlan().remove(w);
}

bool name_taken(const(char)[] name)
    => Collection!WindowsWlan().get(name) !is null;

// The association names only the PHY family; fhss, irbaseband and dmg (11ad) have no equivalent.
WifiPhyMode to_phy_mode(DOT11_PHY_TYPE type) pure
{
    switch (type)
    {
        case DOT11_PHY_TYPE.dsss:
        case DOT11_PHY_TYPE.hrdsss:
            return WifiPhyMode.b;
        case DOT11_PHY_TYPE.ofdm:
            return WifiPhyMode.a;
        case DOT11_PHY_TYPE.erp:
            return WifiPhyMode.g;
        case DOT11_PHY_TYPE.ht:
            return WifiPhyMode.n;
        case DOT11_PHY_TYPE.vht:
            return WifiPhyMode.ac;
        case DOT11_PHY_TYPE.he:
            return WifiPhyMode.ax;
        case DOT11_PHY_TYPE.eht:
            return WifiPhyMode.be;
        default:
            return WifiPhyMode.unknown;
    }
}
