Temporary hAP ac2 RAM build. Do not merge or install to flash.
The patch targets OpenWatt 7161c64c410a5b3e1c4b24d232e5a7de3897bd35 and includes the Qualcomm random source from uRT PR 514.
The board takes a DHCP address. It restarts from flash after ten minutes without /system/uptime, or 75 minutes in total.
