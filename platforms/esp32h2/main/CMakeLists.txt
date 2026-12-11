set(OW_BUILDNAME esp32-h2)
set(OW_NO_WIFI 1)
set(OW_EXTRA_REQUIRES bt esp_hal_usb ieee802154)
include("${CMAKE_CURRENT_LIST_DIR}/../../esp32-common/main.cmake")
