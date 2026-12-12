# Sipeed M0P Dock (BL618)

The radio build uses the BL616 SDK revision pinned by Sipeed and by the uRT Wi-Fi archives.
Use a RISC-V bare-metal GCC with picolibc and the OpenWatt LDC toolchain.

```sh
git clone --filter=blob:none --no-checkout https://github.com/bouffalolab/bouffalo_sdk.git ../bouffalo-sdk
git -C ../bouffalo-sdk sparse-checkout set components/net/lwip/lwip components/utils/log \
    components/wireless/bluetooth/btblecontroller drivers/lhal/include drivers/lhal/src/flash \
    drivers/rfparam drivers/soc/bl616/std examples/wifi/sta/wifi_tcp
git -C ../bouffalo-sdk checkout --detach e6e8da79a50aeb4fcb67ac380c3bd8885cd56faf
make PLATFORM=bl618 CONFIG=release BL618_SDK=../bouffalo-sdk BL618_BLE=1 WITH='dhcp_server ble'
python3 tools/bl618-image.py bin/bl618_release/fw.bin m0p-original-flash.bin m0p.bin
```

Keep the original flash dump for the ROM boot header. The build generates the RF parameters
from `m0p-rf.dts`. The ROM USB loader accepts the packaged image at address zero.
The runtime console uses UART0 at 2,000,000 baud, TX GPIO23 and RX GPIO22.

Without `BL618_SDK` the base target omits the radio. For Wi-Fi alone omit `BL618_BLE=1`
and use `WITH=dhcp_server`. Use a clean build when changing radio options.
The default AP is open, named `OpenWatt-BL618`, and serves DHCP at 192.168.4.1/24.
The AP starts on channel 6 and follows an associated station. Verify DS and HT primary
channel fields on a second device after association.

BLE shares the on-chip radio with Wi-Fi. The controller uses 32 KiB of exchange memory
and runs on the same uRT fibres as the Wi-Fi manager. The observer scans for 10 ms per
100 ms. Only legacy nonconnectable and scannable advertising is supported for transmit.
Connections and GATT are unavailable.

To check reception, run `/interface/ble/get ble1 rx-packets` twice with a nearby advertiser.
To test the STATE LED, run the following commands and look for a smooth two-second pulse.

```text
/binding/gpio/get status-led pwm-channel
/element/set element=system.panel.status.indicate value=breathe
```

Use `value=none` to release the indication override.
