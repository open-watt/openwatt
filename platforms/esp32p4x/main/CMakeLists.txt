set(OW_BUILDNAME esp32-p4x)
set(OW_NO_WIFI 1)
set(OW_EXTRA_REQUIRES esp_hal_usb esp_eth)
include("${CMAKE_CURRENT_LIST_DIR}/../../esp32-common/main.cmake")
