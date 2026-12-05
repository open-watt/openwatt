# =======================================================================
# OpenWatt -- default module set
#
# Included by the main Makefile after third_party/urt/platforms.mk has
# resolved $(PLATFORM) and $(VERSION_FLAG). Resolves the module set
# through modules.mk and exports:
#   FEATURE_DFLAGS   -version=<key> for every module in the set.
#   FEATURE_EXCLUDES Sources (relative to $(SRCDIR)) left out of the build.
#
# Every source under src/ is compiled; each module's `version (key):`
# box decides what it contributes. DEFAULT_MODULES is the set a build
# takes when MODULES is not on the command line, composed from the named
# sets below. A board.mk replaces it with `DEFAULT_MODULES = ...`, or
# adjusts it with BOARD_WITH and BOARD_WITHOUT.
# =======================================================================

LEGACY_FLAGS := HEADLESS:shell MODBUS:modbus HTTP_CLIENT:http_client HTTP_FILESERVER:http_files IPV6:inet6 GATEWAY:gateway RDP:rdp SFP:sfp
legacy_set = $(filter command line environment file override,$(origin $1))
$(if $(call legacy_set,FEATURES),$(error FEATURES= was removed; use MODULES))
$(foreach f,$(LEGACY_FLAGS),$(if $(call legacy_set,$(firstword $(subst :, ,$f))),$(error $(subst :,= was removed; use WITH=,$f) or WITHOUT=$(lastword $(subst :, ,$f)))))

# What urt lacks on this platform cannot be selected.
override PLATFORM_WITHOUT += $(if $(filter 1,$(USE_MBEDTLS))$(filter windows,$(OS)),,aes_gcm) \
    $(if $(filter 1,$(USE_SPIFFS) $(USE_LITTLEFS))$(filter windows linux ubuntu freebsd,$(OS))$(if $(filter bk7231n,$(PLATFORM)),$(BK_TUYA_UF_LIB)),,fs) \
    $(if $(filter windows linux ubuntu,$(OS))$(filter bk7231n bk7231t bl808 esp32 esp32-s2 esp32-s3 esp32-s31 esp32-c2 esp32-c3 esp32-c5 esp32-c6,$(PLATFORM)),,wifi_radio) \
    $(if $(filter windows,$(OS))$(filter bk7231t,$(PLATFORM)),wifi_ap)

include modules.mk

NODE      := aes_gcm ecdsa fs profile sync rdp udp serial spi i2c wpan
L2        := ethernet bridge vlan pcap
WIFI      := wifi_radio wifi_sta wifi_ap
IPV4_HOST := ip_stack inet dhcp_client
GATEWAY   := ip_forward ipv6_ra dhcp_server
HOST_ONLY := $(if $(filter windows linux,$(OS))$(filter unittest,$(CONFIG)),,sfp)
WEB       := tcp http_server websocket api ota automation
FULL      := $(filter-out $(MOD_UMBRELLAS),$(MODULE_KEYS))

ifeq ($(PLATFORM),bk7231n)
    DEFAULT_MODULES ?= $(filter-out i2c,$(NODE)) $(L2) $(WIFI) $(IPV4_HOST) dhcp_server
else ifeq ($(PLATFORM),bk7231t)
    DEFAULT_MODULES ?= $(filter-out i2c,$(NODE)) $(L2) $(WIFI)
else ifneq ($(filter esp8266 esp32-c2 esp32-h2,$(PLATFORM)),)
    DEFAULT_MODULES ?= $(filter-out $(HOST_ONLY) $(GATEWAY),$(FULL))
else
    DEFAULT_MODULES ?= $(filter-out $(HOST_ONLY),$(FULL))
endif

MOD_SELECTORS := MODULES WITH WITHOUT BOARD BOARD_WITH BOARD_WITHOUT DEFAULT_MODULES PLATFORM_WITHOUT TINY
$(foreach v,MODULES WITH WITHOUT PLATFORM_WITHOUT DEFAULT_MODULES BOARD_WITH BOARD_WITHOUT,$(foreach t,$($v),$(if $(findstring %,$t)$(findstring ?,$t),$(error $v: '$t' is not a module name))))
$(foreach t,$(filter $(PLATFORM_WITHOUT),$(MODULES) $(WITH)),$(error $t is not available on PLATFORM=$(PLATFORM)))

ifneq ($(origin MODULES),command line)
    $(call mod_root,default,default $(if $(BOARD),BOARD=$(BOARD),PLATFORM=$(PLATFORM)),$(addsuffix ?,$(DEFAULT_MODULES) $(BOARD_WITH)))
    MOD_ROOTS := default
else
    $(call mod_root,modules,MODULES,$(MODULES))
    MOD_ROOTS := modules
endif
$(call mod_root,with,WITH,$(WITH))
$(call mod_resolve,$(MOD_ROOTS) with,$(call mod_members,$(WITHOUT)) $(PLATFORM_WITHOUT) $(filter-out $(WITH),$(call mod_members,$(BOARD_WITHOUT))))
$(mod_report)

$(foreach m,$(mod_uncarried),$(warning module $m adapts to $(subst $(mod_space), or ,$(MOD_CARRIERS_$m)) and none is selected; it does nothing))
MOD_EXPLAIN := $(foreach m,$(MOD_SET),$(subst $(mod_space),~,$(call mod_chain,$m)))

# TODO: telnet is boxed by the shell split (step 9) and tesla by its twc/vehicle split; until then their sources build only when selected.
FEATURE_EXCLUDES := $(if $(filter telnet,$(MOD_SET)),,protocol/telnet/%)     $(if $(filter tesla_twc tesla_vehicle,$(MOD_SET)),$(if $(filter tesla_vehicle,$(MOD_SET)),,protocol/tesla/vehicle_%),protocol/tesla/%)

FEATURE_DFLAGS += $(addprefix $(VERSION_FLAG),$(MOD_SET))

ifeq ($(FRAMING_DIAGNOSTICS),1)
    FEATURE_DFLAGS += $(VERSION_FLAG)FramingDiagnostics
endif
