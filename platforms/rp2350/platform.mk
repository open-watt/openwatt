PLATFORM ?= rp2350
PLATFORM_MODULES := serial gpio
$(if $(filter command line environment%,$(origin USE_MBEDTLS)),$(if $(filter 1,$(USE_MBEDTLS)),$(error USE_MBEDTLS=1: the urt port links no mbedTLS)))
