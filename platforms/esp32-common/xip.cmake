# Generate a private sections.ld before linking the application. Leave the SDK and bootloader alone.
set(xip_script "${CMAKE_CURRENT_LIST_DIR}/xip-sections.cmake")
set_property(TARGET openwatt.elf APPEND PROPERTY LINK_DEPENDS "${xip_script}")
target_link_options(openwatt.elf BEFORE PRIVATE -Wl,--relax "-L${CMAKE_BINARY_DIR}/xip")
add_custom_command(TARGET openwatt.elf PRE_LINK
    COMMAND "${CMAKE_COMMAND}" -P "${xip_script}"
    WORKING_DIRECTORY "${CMAKE_BINARY_DIR}"
    VERBATIM)
