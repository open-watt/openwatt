set(OW_BUILDNAME esp32-c6)
set(OW_EXTRA_REQUIRES bt esp_driver_usb_serial_jtag ieee802154)
include("${CMAKE_CURRENT_LIST_DIR}/../../esp32-common/main.cmake")

if(NOT CMAKE_SCRIPT_MODE_FILE)
    target_sources(${COMPONENT_LIB} PRIVATE "volatile.c")
    target_link_libraries(${COMPONENT_LIB} INTERFACE "-Wl,--wrap=urt_esp_nvs_init" "-Wl,--wrap=esp_wifi_scan_get_ap_record" "-Wl,--wrap=esp_wifi_scan_stop" "-Wl,--wrap=esp_wifi_clear_ap_list")
endif()
