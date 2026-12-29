# esp-idf#19797: pre-v3 ROM has no interrupt type setter. LLD evaluates its unused alias.
if(NOT CONFIG_IDF_TARGET_ESP32P4 OR NOT CONFIG_ESP32P4_SELECTS_REV_LESS_V3 OR NOT CONFIG_COMPILER_USE_LLD)
    return()
endif()

execute_process(COMMAND git rev-parse HEAD WORKING_DIRECTORY "${IDF_PATH}"
                OUTPUT_VARIABLE revision OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
set(api "${IDF_PATH}/components/riscv/ld/rom.api.ld")
set(rom "${IDF_PATH}/components/esp_rom/esp32p4/ld/esp32p4.rom.eco0_4.ld")
file(SHA256 "${api}" api_hash)
file(SHA256 "${rom}" rom_hash)
if(NOT revision STREQUAL "6b6da3bcfd20af7c58b3285aa05753072ff02615" OR
   NOT api_hash STREQUAL "b09ca36783bee76fe4b59cc94fd45d7c44fa026b69d8dc08f9a2d430bcde58f9" OR
   NOT rom_hash STREQUAL "d981e64acca46cfa7a1ece367c29a6f00dd1d2d6b90a5c4b7a7cb2df3321395b")
    message(FATAL_ERROR "Recheck the pre-v3 P4 ROM alias workaround against this SDK")
endif()

idf_component_get_property(riscv_lib riscv COMPONENT_LIB)
get_target_property(options ${riscv_lib} INTERFACE_LINK_OPTIONS)
list(FIND options "SHELL:-T rom.api.ld" index)
if(index EQUAL -1)
    message(FATAL_ERROR "Missing RISC-V ROM API linker script")
endif()

file(READ "${api}" script)
string(REPLACE "PROVIDE ( esprv_int_set_type = esprv_intc_int_set_type );" "" script "${script}")
set(local_api "${CMAKE_CURRENT_BINARY_DIR}/p4.rom.api.ld")
file(CONFIGURE OUTPUT "${local_api}" CONTENT "${script}" @ONLY)
list(REMOVE_AT options ${index})
list(INSERT options ${index} "SHELL:-T '${local_api}'")
set_property(TARGET ${riscv_lib} PROPERTY INTERFACE_LINK_OPTIONS "${options}")
