# hAP ac² Wi-Fi

The IPQ4018 driver loads the same unmodified QCA4019 firmware on both radios. Keep the [Qualcomm Atheros notice](LICENSE.QualcommAtheros-ath10k) with distributions containing this image.

| File | Source | SHA-256 |
| --- | --- | --- |
| firmware-5.bin | [linux-firmware b50f6f2](https://gitlab.com/kernel-firmware/linux-firmware/-/blob/b50f6f2c307df1b7338fae0122ba8fc37df819e7/ath10k/QCA4019/hw1.0/firmware-5.bin) | ce5ff248312aef77c620eb93d5bc290ddf68447c5ac9c91c845abab7163a9e70 |
| lzor-dictionary.bin | MikroTik RouterOS LZOR dictionary, obtained from the OpenWrt RouterBOOT hard_config driver and matched byte for byte in RouterOS ARM 6.49.17 and 7.20.6 | d70a96521767ddf6a86be25f4ddf1c7ce393b55024c02013aeb0b199d4e63231 |

The dictionary supplies the initial LZO stream. Each board supplies its own calibration and board data in the WLAN tag of RouterBOOT hard_config. Port 0 uses record 0x8001 and port 1 uses 0x8201. Each record expands to two 12,064-byte blocks. The loader checks the length and checksum of both before making that radio available.

## Default access points

Both access points start open, and the console has no password. OpenWatt also routes from them to `ether1`. Secure or disable them once the board is set up.
