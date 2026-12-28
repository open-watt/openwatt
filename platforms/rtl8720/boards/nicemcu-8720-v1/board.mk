BOARD_PLATFORM := rtl8720
BOARD_FLASH_SIZE := 4MB
# From the second KM4 slot at 0x21D000 up to the filesystem. The first slot is larger.
BOARD_KM4_BYTES := 1912832
# The top 64 KiB, clear of boot, both image slots, calibration and vendor settings.
BOARD_FS_START := 0x3F0000
BOARD_FS_END := 0x400000
FS_BACKEND := littlefs
BOARD_PSRAM_SIZE := 0MB
FEATURES ?= switch-ip
# Wi-Fi and Bluetooth need Realtek's driver, from third_party/urt/tools/fetch_ameba_sdk.sh.
AMEBA_WLAN ?= 1
BOARD_MODULES := gpio $(if $(filter 1,$(AMEBA_WLAN)),ble)
