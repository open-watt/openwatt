module driver.ethernet;

// Platform-selected ethernet driver backend(s). manager.plugin registers
// `driver.ethernet` and the version ladder here resolves to the right
// concrete *Module struct. Add entries below as new backends land
// (driver/posix/ethernet.d, driver/baremetal/ethernet.d, ...).

version (Windows)
{
    import driver.windows.ethernet;
    alias EthernetModule = WindowsPcapEthernetModule;
}
else version (linux)
{
    import driver.linux.ethernet;
    alias EthernetModule = LinuxRawEthernetModule;
}
else
{
    import manager.features : has;
    import urt.driver.ethernet : eth_ports, num_ethernet;

    // Only the switch module can use a switch's ports, so without it a board with no other MAC has no Ethernet.
    enum bool has_builtin_ethernet = {
        foreach (ubyte mac; 0 .. num_ethernet)
        {
            if (has!"eth_switch" || eth_ports(mac) == 1)
                return true;
        }
        return false;
    }();

    static if (has_builtin_ethernet)
    {
        import driver.baremetal.ethernet;
        alias EthernetModule = BuiltinEthernetModule;
    }
}
