BOARD_PLATFORM := bk7258
BOARD_FLASH_SIZE := 8MB
# The factory bootloader's application slot, 0x11000 to 0x1dc000 in flash.
BOARD_APP_BYTES := 1880064
# Above the write protection, and clear of the factory firmware's download area at 0x5c0000.
BOARD_UPDATE_START := 0x400000
BOARD_UPDATE_END := 0x5C0000
# Where the factory bootloader looks for the two copies of its update record. Reserving it also lets OpenWatt put back
# the factory's protection of the lower 4 MiB, which the bootloader extends to the whole flash after an install.
BOARD_UPDATE_RECORD_START := 0x7CB000
BOARD_UPDATE_RECORD_END := 0x7CD000
# Clear of the factory firmware's settings at 0x5c6000 and 0x7ed000.
BOARD_FS_START := 0x600000
BOARD_FS_END := 0x7C0000
FS_BACKEND := littlefs
BOARD_PSRAM_SIZE := 0MB
FEATURES ?= switch-ip
BOARD_MODULES := gpio
