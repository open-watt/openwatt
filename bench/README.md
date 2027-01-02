Temporary hAP ac2 RAM build. Do not merge or install to flash.
The patch targets OpenWatt e55c8f29c09f090508bd8801b8ef6dab85ea4c6b and includes the Qualcomm random source from uRT PR 514.
The board takes a DHCP address. It restarts from flash after ten minutes without /system/uptime, or 75 minutes in total.
