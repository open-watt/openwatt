BOARD_PLATFORM := bk7239n
BOARD_FLASH_SIZE := 4MB
# The factory bootloader's application slot, 0x11000 to 0x1dc000 in flash.
BOARD_APP_BYTES := 1880064
# The factory bootloader takes updates from 0x253000, and erases 0x11000 to 0x253000 to install one.
BOARD_UPDATE_START := 0x253000
BOARD_UPDATE_END := 0x37C000
# Clear of the factory firmware's settings at 0x3fc000.
BOARD_FS_START := 0x37C000
BOARD_FS_END := 0x3FC000
FS_BACKEND := littlefs
BOARD_PSRAM_SIZE := 0MB
FEATURES ?= switch-ip
BOARD_MODULES := gpio
