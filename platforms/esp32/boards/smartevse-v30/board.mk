# SmartEVSE v3.0: ESP32-D0WD-V3, 4 MB flash, no PSRAM.
# HTTP provides the setup, API, sync, and OTA control plane.
BOARD_FLASH_SIZE := 4MB
BOARD_PSRAM_SIZE := 0MB
PLATFORM_MODULES := $(filter-out i2c gpio ble littlefs,$(PLATFORM_MODULES)) smartevse spiffs
APP_MODULES := node ip ipv6 dhcp_client web
TINY ?= 1
IDF_LOG_LEVEL ?= warn
PRESERVE_NVS ?= 1
BOARD_OTA_FILENAME := firmware.bin

BOARD_VERSIONS := SmartEVSE_v30,Iram8BitSlowMemory
