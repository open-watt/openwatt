PLATFORM ?= ipq4018
PLATFORM_MODULES := gpio spi ethernet
$(if $(filter command line environment%,$(origin USE_MBEDTLS)),$(if $(filter 1,$(USE_MBEDTLS)),$(error USE_MBEDTLS=1: the urt port links no mbedTLS)))
