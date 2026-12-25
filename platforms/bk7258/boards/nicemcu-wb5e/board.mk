BOARD_PLATFORM := bk7258
BOARD_FLASH_SIZE := 8MB
# The factory bootloader's application slot, 0x11000 to 0x1dc000 in flash.
BOARD_APP_BYTES := 1880064
# Clear of the factory firmware's settings at 0x5c6000 and 0x7ed000.
BOARD_FS_START := 0x600000
BOARD_FS_END := 0x7C0000
FS_BACKEND := littlefs
BOARD_PSRAM_SIZE := 0MB
FEATURES ?= switch-ip
# Wi-Fi needs Beken's driver, from third_party/urt/tools/fetch_beken_idk.sh.
BK7258_WLAN ?= 1
BOARD_MODULES := gpio $(if $(filter 1,$(BK7258_WLAN)),ble)
