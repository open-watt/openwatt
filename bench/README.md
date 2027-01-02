Temporary hAP ac2 RAM build. Do not merge or install to flash.
The patch targets OpenWatt cb813251fe3fc9034fff6e027e300cae104ad4b9 and includes the Qualcomm random source from uRT PR 514.
The board takes a DHCP address. It restarts from flash after ten minutes without /system/uptime, or 75 minutes in total.
