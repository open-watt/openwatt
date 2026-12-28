file(READ "esp-idf/esp_system/ld/sections.ld" script)
set(helpers "*libgcc.a:save-restore.*(.literal .literal.* .text .text.*)")
set(start " _text_start = ABSOLUTE(.);")
string(FIND "${script}" "${helpers}" source)
string(FIND "${script}" "${start}" dest)
string(FIND "${script}" "${helpers}" last_source REVERSE)
string(FIND "${script}" "${start}" last_dest REVERSE)
if(source LESS 0 OR dest LESS source OR NOT source EQUAL last_source OR NOT dest EQUAL last_dest)
    message(FATAL_ERROR "Unexpected IDF register helper placement")
endif()

# Keep uRT and the register helpers within short jump range of the surrounding D code.
string(REPLACE "${helpers}" "" script "${script}")
string(REPLACE "${start}" "${start}
    *libmain.a:openwatt(.text._D7manager*)
    *libmain.a:openwatt(.text._D3urt*)
    ${helpers}
    *libmain.a:openwatt(.text._D*)" script "${script}")
file(WRITE "xip/sections.ld" "${script}")
