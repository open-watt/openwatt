PLATFORM ?= bk7231n
PLATFORM_MODULES := serial wifi $(if $(BK_TUYA_UF_LIB),tuya_uf)
APP_MODULES := node inet dhcp
$(if $(filter command line environment%,$(origin USE_MBEDTLS)),$(if $(filter 1,$(USE_MBEDTLS)),$(error USE_MBEDTLS=1: the urt port links no mbedTLS)))
