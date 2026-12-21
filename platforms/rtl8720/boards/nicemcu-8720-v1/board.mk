BOARD_PLATFORM := rtl8720
BOARD_FLASH_SIZE := 4MB
BOARD_KM4_BYTES := 962560
# The top 64 KiB, clear of boot, both image slots, calibration and vendor settings.
BOARD_FS_START := 0x3F0000
BOARD_FS_END := 0x400000
FS_BACKEND := littlefs
BOARD_PSRAM_SIZE := 0MB
FEATURES ?= switch-ip
BOARD_MODULES := gpio
