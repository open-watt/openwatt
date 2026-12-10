# Wireless-Tag WT99P4C5-S1: a WT0132P4-A1 module (ESP32-P4 N16R32) on a carrier with
# an IP101GRI Ethernet PHY, an ESP32-C5-WROOM-1 over SDIO, RS485, and an SD slot.
# Pre-v3.0 silicon (the part reads as v1.0), so the board sits under esp32p4, not esp32p4x.
# No feature overrides: this board keeps the normal full OpenWatt image.
BOARD_FLASH_SIZE := 16MB
BOARD_PSRAM_SIZE := 32MB

# The IP101GRI on the RJ45; system.conf creates the interface.
USE_ETHERNET := 1
PLATFORM_MODULES += ethernet
