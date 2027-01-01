/// The Wi-Fi functions that the interfaces call. They are urt.driver.wifi's own where the chip runs stations and
/// access points itself. For a chip with a bare radio, our MAC stands behind functions of the same names here.
module driver.wifi_mac;

public import urt.driver.wifi;

version (wifi_radio):

// WIFI_MAC chooses where a chip offers both.
version (WifiMacOwn)
    private enum own_mac = true;
else version (WifiMacVendor)
    private enum own_mac = false;
else
{
    static assert(wifi_api != (WifiApi.managed | WifiApi.radio), "this platform needs a default for WIFI_MAC");
    private enum own_mac = wifi_api == WifiApi.radio;
}
static assert(wifi_api & (own_mac ? WifiApi.radio : WifiApi.managed), own_mac ? "this chip has no bare radio for WIFI_MAC=own" : "this chip has no Wi-Fi MAC for WIFI_MAC=vendor");

static if (own_mac):

import driver.wifi_mac.port;
import urt.driver.wifi_radio : common_streams, Encapsulation, frequency, ht_short_guard_20, ht_short_guard_40, monitor_link, station_link;
import urt.result : InternalResult, Result;
import urt.time : MonoTime;

nothrow @nogc:

void wifi_set_ready_callback(WifiReadyCallback callback)
{
    foreach (ref p; _ports)
        p.on_ready = callback;
    urt.driver.wifi.wifi_set_ready_callback(callback);
}

Result wifi_open(ref Wifi wifi, ubyte port, ref const WifiConfig cfg)
{
    if (port >= num_wifi || !wifi_band_supported(port, cfg.band))
        return InternalResult.invalid_parameter;
    auto p = &_ports[port];
    if (p.opened || cfg.max_width > 80 || (cfg.channel && !frequency(port, cfg.channel)) || !p.open(wifi_radio(port), port, cfg))
        return InternalResult.failed;
    wifi.port = port;
    p.wake();
    return Result.success;
}

/// Ends all activity. Keep calling wifi_service until this returns true, then close the radio.
bool wifi_stop(ref Wifi wifi)
{
    auto p = &_ports[wifi.port];
    if (!p.closing)
    {
        p.closing = true;
        if (!p.radio.settled)
        {
            p.radio.stop();
            p.wake();
        }
    }
    return p.radio.settled;
}

// A radio that fails to start is tried again from wifi_service, and accepts a mode meanwhile.
bool wifi_starting(ref const Wifi)
    => false;
bool wifi_failed(ref const Wifi)
    => false;

void wifi_close(ref Wifi wifi)
{
    _ports[wifi.port].close();
    wifi.port = ubyte.max;
}

Result wifi_set_mode(ref Wifi wifi, WifiMode mode)
{
    _ports[wifi.port].set_mode(mode);
    _ports[wifi.port].wake();
    return Result.success;
}

Result wifi_sta_configure(ref Wifi wifi, ref const WifiStaConfig cfg)
{
    static if (with_station)
        return outcome(_ports[wifi.port].configure_station(cfg));
    else
        return InternalResult.unsupported;
}

const(char)[] wifi_sta_status_message(ref Wifi wifi)
    => _ports[wifi.port].station_message;

Result wifi_sta_connect(ref Wifi wifi)
{
    auto p = &_ports[wifi.port];
    if (!p.runs_station || !p.network_length)
        return InternalResult.failed;
    p.join_wanted = true;
    p.wake();
    return Result.success;
}

Result wifi_sta_disconnect(ref Wifi wifi)
{
    static if (with_station)
    {
        _ports[wifi.port].abandon();
        _ports[wifi.port].wake();
    }
    return Result.success;
}

Result wifi_ap_configure(ref Wifi wifi, ref const WifiApConfig cfg, WifiVif vif = WifiVif.ap)
{
    const configured = _ports[wifi.port].configure_ap(vif - WifiVif.ap, cfg);
    _ports[wifi.port].wake();
    return outcome(configured);
}

Result wifi_ap_stop(ref Wifi wifi, WifiVif vif)
{
    auto p = &_ports[wifi.port];
    if (!p.opened || !is_ap_vif(vif))
        return InternalResult.failed;
    p.aps[vif - WifiVif.ap].wanted = false;
    p.aps[vif - WifiVif.ap].stopping = true;
    p.wake();
    return Result.success;
}

Result wifi_ap_set_max_clients(ref Wifi wifi, WifiClientCount max_clients, WifiVif vif = WifiVif.ap)
{
    if (!is_ap_vif(vif))
        return InternalResult.failed;
    _ports[wifi.port].aps[vif - WifiVif.ap].max_clients = max_clients < WifiRadio.clients ? max_clients : WifiRadio.clients;
    return Result.success;
}

size_t wifi_ap_get_clients(ref Wifi wifi, WifiStaInfo[] buf)
{
    size_t count;
    foreach (ref client; _ports[wifi.port].clients)
    {
        if (client.state == ClientState.open && count < buf.length)
            buf[count++] = WifiStaInfo(client.mac, client.rssi);
    }
    return count;
}

version (wifi_scan)
{
    Result wifi_scan_start(ref Wifi wifi, ref const WifiScanConfig cfg)
    {
        const started = _ports[wifi.port].request_scan(cfg);
        _ports[wifi.port].wake();
        return outcome(started);
    }

    void wifi_scan_stop(ref Wifi wifi)
    {
        _ports[wifi.port].stop_scan();
    }

    size_t wifi_scan_get_results(ref Wifi wifi, WifiScanResult[] buf)
        => _ports[wifi.port].scan_results(buf);
}

Result wifi_tx(ref Wifi wifi, WifiVif vif, const(ubyte)[] data)
    => outcome((vif == WifiVif.sta || is_ap_vif(vif)) && _ports[wifi.port].send(vif, data));

void wifi_set_rx_callback(ref Wifi wifi, WifiRxCallback callback)
{
    _ports[wifi.port].on_receive = callback;
}

Result wifi_raw_tx(ref Wifi wifi, const(ubyte)[] frame)
{
    auto p = &_ports[wifi.port];
    return outcome(p.running && p.links[monitor_link] == Link.up && p.may_start(p.channel) && frame.length >= 10 &&
        p.radio.transmit(monitor_link, frame, Encapsulation.raw, true, 16) >= 0);
}

void wifi_set_raw_rx_callback(ref Wifi wifi, WifiRawRxCallback callback)
{
    _ports[wifi.port].on_raw = callback;
    _ports[wifi.port].wake();
}

// Nothing waits between the radio and the caller, so nothing is dropped there.
uint wifi_take_rx_drops(ref Wifi)
    => 0;
uint wifi_take_raw_rx_drops(ref Wifi)
    => 0;
uint wifi_take_event_drops(ref Wifi)
    => 0;

Result wifi_get_mac(ref Wifi wifi, WifiVif vif, ref ubyte[6] mac)
{
    if (vif != WifiVif.sta && !is_ap_vif(vif))
        return InternalResult.failed;
    mac = _ports[wifi.port].macs[vif == WifiVif.sta ? station_link : ap_link(vif - WifiVif.ap)];
    return Result.success;
}

Result wifi_set_mac(ref Wifi, WifiVif, ref const ubyte[6])
    => InternalResult.unsupported;

Result wifi_set_channel(ref Wifi wifi, ubyte channel)
{
    if (!frequency(wifi.port, channel))
        return InternalResult.failed;
    _ports[wifi.port].fixed_channel = channel;
    _ports[wifi.port].wake();
    return Result.success;
}

ubyte wifi_get_channel(ref const Wifi wifi)
    => _ports[wifi.port].channel;

byte wifi_get_rssi(ref Wifi wifi)
    => _ports[wifi.port].station_rssi;

bool wifi_get_sta_link_info(ref Wifi wifi, ref WifiStaLinkInfo info)
{
    auto p = &_ports[wifi.port];
    if (p.station != Station.connected)
        return false;
    const fast = wifi.port != 0;
    info = WifiStaLinkInfo.init;
    info.bssid = p.bss.bssid;
    info.rssi = p.station_rssi;
    info.band = fast ? WifiBand._5ghz : WifiBand._2_4ghz;
    info.phy_mode = p.bss.ability.vht && fast ? WifiPhyMode.ac : p.bss.ability.ht ? WifiPhyMode.n : fast ? WifiPhyMode.a : WifiPhyMode.g;
    info.bandwidth = p.station_width;
    const streams = common_streams(p.bss.ability, fast);
    info.nss = cast(ubyte)(streams < WifiRadio.streams ? streams : WifiRadio.streams);
    info.short_gi = (p.bss.ability.ht_caps & (ht_short_guard_20 | ht_short_guard_40)) != 0;
    return true;
}

bool wifi_get_capability(ref Wifi wifi, WifiBand band, ref WifiCapability caps)
{
    if (band == WifiBand.any || !wifi_band_supported(wifi.port, band))
        return false;
    caps = WifiCapability(band, band == WifiBand._5ghz ? WifiPhyMode.ac : WifiPhyMode.n, _ports[wifi.port].width_limit, WifiRadio.streams);
    return true;
}

Result wifi_set_tx_power(ref Wifi wifi, byte power_dbm)
{
    if (power_dbm < 0)
        return InternalResult.failed;
    _ports[wifi.port].radio.set_power(power_dbm);
    return Result.success;
}

void wifi_set_event_callback(ref Wifi wifi, WifiEventCallback callback)
{
    _ports[wifi.port].on_event = callback;
}

/// True if work remains, and then the caller has to come back without waiting for the ready callback.
bool wifi_service(ref Wifi wifi, size_t budget = 32)
    => _ports[wifi.port].service();

/// Service the radio at this time even without a ready callback. Zero means no deadline.
MonoTime wifi_service_deadline(ref Wifi wifi)
    => _ports[wifi.port].deadline;


private:

version (wifi_sta) enum with_station = true;
else enum with_station = false;
version (wifi_ap) enum with_aps = true;
else enum with_aps = false;
version (wifi_scan) enum with_scan = true;
else enum with_scan = false;
alias Port = WifiPort!(WifiRadio, with_station, with_aps || !with_station, with_scan);

static assert(WifiRadio.access_points == wifi_max_aps && WifiRadio.clients == wifi_max_ap_clients);
static assert(__traits(isZeroInit, Port), "the Wi-Fi state would be stored in the image");
__gshared Port[num_wifi] _ports;

bool is_ap_vif(WifiVif vif) pure
    => vif >= WifiVif.ap && vif < WifiVif.ap + wifi_max_aps;

Result outcome(bool ok)
    => ok ? Result.success : InternalResult.failed;
