PLATFORM ?= mt7621
PLATFORM_MODULES := serial i2c gpio ethernet
ifeq ($(OS),linux)
    PLATFORM_MODULES += hostfs
else
    $(if $(filter command line environment%,$(origin USE_MBEDTLS)),$(if $(filter 1,$(USE_MBEDTLS)),$(error USE_MBEDTLS=1: the urt port links no mbedTLS off Linux)))
endif
