BOARD_FLASH_SIZE := 16MB
BOARD_PSRAM_SIZE := 16MB

# The YT8531 on the RJ45; system.conf creates the interface.
USE_ETHERNET := 1
PLATFORM_MODULES += ethernet
