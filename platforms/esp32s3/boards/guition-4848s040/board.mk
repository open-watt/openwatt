# Guition 4848S040: ESP32-S3, 480x480 ST7701 RGB panel, GT911 touch.
BOARD_PLATFORM := esp32-s3
BOARD_FLASH_SIZE := 16MB
BOARD_PSRAM_SIZE := 8MB
BOARD_MODULES := display_guition_rgb touch_gt911
BOARD_VERSIONS := Guition4848S040
ESP_BOARD_COMPONENT = $(if $(filter display_guition_rgb,$(MOD_SET)),board_driver)
