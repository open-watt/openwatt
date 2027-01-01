Temporary hAP ac2 RAM build with the shared station and access point code. Do not merge or install to flash.
The patch targets OpenWatt 731cbfa2 with uRT 2571b33a and includes the Qualcomm random source from uRT PR 514.
The board takes a DHCP address. It restarts from flash after ten minutes without /system/uptime, or 75 minutes in total.
The build uses the unmodified QCA4019 hw1.0 firmware-5.bin from linux-firmware b50f6f2c307df1b7338fae0122ba8fc37df819e7.
Keep LICENSE.QualcommAtheros-ath10k with the firmware and the resulting kernel.
The LZOR decompression dictionary comes from the OpenWrt RouterBOOT hard_config driver.
Each board reads its own calibration at runtime.
