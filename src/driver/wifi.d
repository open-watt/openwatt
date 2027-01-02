module driver.wifi;

version (wifi_radio):

import urt.driver.wifi : num_wifi;

// Platform-selected wifi driver backend(s). manager.plugin registers
// `driver.wifi` and the conditional aliases here resolve to the right
// concrete *Module struct. Add entries below as new backends land
// (driver/posix/wifi.d, ...).
//
// NB: the wifi-side hierarchy is more complicated than ethernet because
// of the existing WiFiInterface (radio) / WLANInterface (station) /
// APInterface (AP) layering. See SHELVED notes at the top of
// driver/windows/wifi.d for the full design plan.

version (Windows)
{
    import driver.windows.wifi;
    alias WifiModule = WindowsWifiModule;
    version (wifi_sta)
    {
        import driver.windows.wifi_sta;
        alias WifiStaModule = WindowsWlanModule;
    }
}
else version (linux)
{
    import driver.linux.wifi;
    alias WifiModule = LinuxWifiModule;
    version (wifi_sta)
    {
        import driver.linux.wifi_sta;
        alias WifiStaModule = LinuxWlanModule;
    }
    version (wifi_ap)
    {
        import driver.linux.wifi_ap;
        alias WifiApModule = LinuxApModule;
    }
    version (wifi_scan)
    {
        import driver.linux.wifi_scan;
        alias WifiScanModule = LinuxScanModule;
    }
}
else static if (num_wifi > 0)
{
    import driver.baremetal.wifi;
    alias WifiModule = BuiltinWifiModule;
    version (wifi_sta)
    {
        import driver.baremetal.wifi_sta;
        alias WifiStaModule = BuiltinWlanModule;
    }
    version (wifi_ap)
    {
        import driver.baremetal.wifi_ap;
        alias WifiApModule = BuiltinApModule;
    }
    version (wifi_scan)
    {
        import driver.baremetal.wifi_scan;
        alias WifiScanModule = BuiltinScanModule;
    }
}
