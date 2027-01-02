Temporary hAP ac2 RAM build. Do not merge or install to flash.
The patch targets OpenWatt cccb54035ce70ad2090f9f96514a877516d3f922 and includes the Qualcomm random source from uRT PR 514.
The board takes a DHCP address. It restarts from flash after ten minutes without /system/uptime, or 75 minutes in total.
