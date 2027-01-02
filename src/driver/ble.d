module driver.ble;

version (ble):

// Platform-selected BLE driver backend(s). manager.plugin registers
// `driver.ble` and the conditional aliases here resolve to the right
// concrete *Module struct.
//
// Radios that speak HCI run OpenWatt's own host. The others bring a host with
// their system, behind urt.driver.ble (windows WinRT, esp32 NimBLE).

import urt.driver.ble : num_ble;
import urt.driver.ble_hci : num_ble_hci;

version (linux)
{
    import driver.linux.ble;
    alias BLEDriverModule = LinuxBLEModule;
}
else static if (num_ble_hci > 0)
{
    import driver.baremetal.ble_hci;
    alias BLEDriverModule = BuiltinHciBLEModule;
}
else static if (num_ble > 0)
{
    import driver.baremetal.ble;
    alias BLEDriverModule = BuiltinBLEModule;
}
