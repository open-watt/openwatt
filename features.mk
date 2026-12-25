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
# box decides what it contributes. The legacy variables below give the
# default set when MODULES is not on the command line; platforms and
# board.mk files still set them.
#
#   FEATURES        switch      - L2 packet fabric, no IP; a coprocessor data plane.
#                   switch-ip   - switch + the IP stack and DHCP.
#                   switch-http - switch-ip + HTTP, API, sync and OTA, without TLS.
#                   switch-https - switch-http + TLS.
#                   full        - every module (the default).
#
#   TINY            Set by third_party/urt/platforms.mk for small targets; a
#                   size hint. GATEWAY defaults to 0 under it.
#
#   HEADLESS=1      drops shell. MODBUS, HTTP_CLIENT, HTTP_FILESERVER, IPV6,
#   GATEWAY, RDP, SFP drop modbus, http_client, http_files, inet6,
#                   ip_forward/ipv6_ra/dhcp_server, rdp and sfp when 0.
#                   SFP defaults to 1 on Windows, Linux and unittest builds.
# =======================================================================

# -- Per-platform defaults -----------------------------------------------
# Set BEFORE the ?= fallbacks below.

# What a platform's default set adds beyond its tier; BK7231N's provisioning AP serves DHCP.
PLATFORM_WITH :=
ifeq ($(PLATFORM):$(origin FEATURES),bk7231n:undefined)
    ifeq ($(filter wifi wifi_radio wifi_ap ip_stack inet udp dhcp_server,$(WITHOUT) $(BOARD_WITHOUT))$(filter 0,$(GATEWAY)),)
        PLATFORM_WITH := ip_stack inet dhcp_server
    endif
endif
ifneq ($(filter bl808 rtl8720 bk7258 bk7239n,$(PLATFORM)),)
    PLATFORM_WITH := ble
endif

PLATFORM_DEFAULT_WITHOUT :=
ifneq ($(filter bk7231n bk7231t,$(PLATFORM)),)
    FEATURES ?= switch
    HEADLESS ?= 1
    PLATFORM_DEFAULT_WITHOUT := i2c
endif

# -- Defaults ------------------------------------------------------------

FEATURES ?= full
HEADLESS ?= 0
MODBUS ?= 1
HTTP_CLIENT ?= 1
HTTP_FILESERVER ?= 1
IPV6 ?= 1
ifeq ($(TINY),1)
  GATEWAY ?= 0
endif
GATEWAY ?= 1
ifneq ($(filter windows linux,$(OS))$(filter unittest,$(CONFIG)),)
  SFP ?= 1
endif
SFP ?= 0
RDP ?= 1

# -- Validate ------------------------------------------------------------

ifeq ($(filter $(FEATURES),switch switch-ip switch-http switch-https full),)
    $(error Unknown FEATURES='$(FEATURES)'; valid: switch | switch-ip | switch-http | switch-https | full)
endif
ifneq ($(filter-out 0 1,$(MODBUS) $(HTTP_CLIENT) $(HTTP_FILESERVER) $(IPV6) $(GATEWAY) $(RDP) $(SFP)),)
    $(error MODBUS, HTTP_CLIENT, HTTP_FILESERVER, IPV6, GATEWAY, RDP and SFP must be 0 or 1)
endif

# -- Module selection ----------------------------------------------------

# The backend driver.fs mounts at the root; a board.mk picks another with FS_BACKEND, and a platform with none leaves fs out.
FS_BACKEND ?= $(if $(filter windows linux ubuntu freebsd,$(OS)),host,$(if $(filter esp% bl808,$(PLATFORM)),littlefs,$(if $(and $(filter bk7231n,$(PLATFORM)),$(BK_TUYA_UF_LIB)),tuya_uf)))
# FatFs and the SD card driver stay out of the default set: a build names them.
FS_OPT_IN := $(sort $(filter sdmmc fs_fatfs,$(MODULES) $(WITH) $(PLATFORM_WITH) $(BOARD_MODULES)) $(if $(filter unittest,$(CONFIG)),sdmmc) $(if $(filter unittest/linux,$(CONFIG)/$(OS)),fs_fatfs))
SDMMC_HOST := $(filter bl618 esp32 esp32-s3 esp32-p4 esp32-p4x,$(PLATFORM))
FS_MODULES := fs_$(FS_BACKEND) $(if $(filter unittest/linux,$(CONFIG)/$(OS)),fs_littlefs)

# Hosts and routers, the targets with Ethernet ports to spare.
MULTI_PORT := $(filter windows linux ubuntu,$(OS))$(filter mt7621 ipq4018 ipq6010,$(PLATFORM))

# What urt lacks on this platform cannot be selected; a board.mk drops more from its default set with BOARD_WITHOUT.
override PLATFORM_WITHOUT += $(filter-out $(BOARD_MODULES),routerboot) $(if $(filter 1,$(USE_MBEDTLS))$(filter windows,$(OS)),,aes_gcm) \
    $(if $(FS_BACKEND)$(filter fs_fatfs,$(FS_OPT_IN)),,fs) $(filter-out $(FS_MODULES),fs_host fs_littlefs fs_spiffs fs_tuya_uf) \
    $(if $(SDMMC_HOST)$(filter unittest,$(CONFIG)),,sdmmc) $(if $(or $(SDMMC_HOST),$(and $(filter linux ubuntu,$(PLATFORM)),$(filter host,$(FS_BACKEND)))),,fs_fatfs) \
    $(if $(filter windows linux ubuntu,$(OS))$(filter bk7231n bk7231t bk7238 bl808 rtl8720 bk7258 bk7239n esp32 esp32-s2 esp32-s3 esp32-s31 esp32-c2 esp32-c3 esp32-c5 esp32-c6 ipq4018,$(PLATFORM))$(filter bl618:1,$(PLATFORM):$(BL618_WIFI_ADAPTER)),,wifi_radio) \
    $(if $(filter windows,$(OS))$(filter bk7231t,$(PLATFORM)),wifi_ap) \
    $(if $(MULTI_PORT),,eth_switch) \
    $(if $(filter windows,$(OS))$(filter rtl8720 esp32%,$(PLATFORM)),wifi_scan)

include modules.mk

LEGACY_MODS_switch := aes_gcm ecdsa fs fs_host fs_littlefs fs_spiffs fs_tuya_uf i2c wifi_radio wifi_sta wifi_ap wifi_scan shell sync profile bridge vlan udp rdp pcap_binary pcap_cli serial wpan ethernet eth_switch spi sfp
LEGACY_MODS_switch-ip := $(LEGACY_MODS_switch) ip_stack inet inet6 tcp ip_forward ipv6_ra dhcp_client dhcp_server
LEGACY_MODS_switch-http := $(LEGACY_MODS_switch-ip) http_server http_client http_binding websocket http_files api ota automation
LEGACY_MODS_switch-https := $(LEGACY_MODS_switch-http) tls

LEGACY_BARRED = $(if $(filter 0,$(MODBUS)),modbus) $(if $(filter 0,$(HTTP_CLIENT)),http_client) \
    $(if $(filter 0,$(HTTP_FILESERVER)),http_files) $(if $(filter 0,$(IPV6)),inet6) \
    $(if $(filter 0,$(GATEWAY)),ip_forward ipv6_ra dhcp_server) $(if $(filter 0,$(RDP)),rdp) \
    $(if $(filter 0,$(SFP)),sfp) $(if $(MULTI_PORT),,lag) $(if $(filter 1,$(HEADLESS)),shell) $(if $(filter 1,$(TINY)),wifi_scan)

FS_OPT_IN_BARRED := $(filter-out $(FS_OPT_IN) $(if $(filter fs_fatfs,$(FS_OPT_IN)),sdmmc),fs_fatfs sdmmc)

mod_comma := ,
MOD_SELECTORS := MODULES WITH WITHOUT BOARD BOARD_MODULES BOARD_WITHOUT PLATFORM_WITHOUT TINY FEATURES HEADLESS MODBUS HTTP_CLIENT HTTP_FILESERVER IPV6 GATEWAY RDP SFP
LEGACY_CLI := $(foreach v,FEATURES HEADLESS MODBUS HTTP_CLIENT HTTP_FILESERVER IPV6 GATEWAY RDP SFP,$(if $(filter command line,$(origin $v)),$v))
$(foreach v,$(LEGACY_CLI),$(warning $v= is deprecated; select modules with MODULES$(mod_comma) WITH and WITHOUT))
$(foreach v,MODULES WITH WITHOUT PLATFORM_WITHOUT BOARD_WITHOUT,$(foreach t,$($v),$(if $(findstring %,$t)$(findstring ?,$t),$(error $v: '$t' is not a module name))))
$(foreach t,$(filter $(PLATFORM_WITHOUT),$(MODULES) $(WITH)),$(error $t is not available on PLATFORM=$(PLATFORM)))

ifneq ($(origin MODULES),command line)
    $(call mod_root,default,default FEATURES=$(FEATURES),$(if $(filter full,$(FEATURES)),full,$(addsuffix ?,$(filter-out $(PLATFORM_DEFAULT_WITHOUT),$(LEGACY_MODS_$(FEATURES))) $(PLATFORM_WITH))))
    $(call mod_root,board,BOARD=$(BOARD),$(filter-out $(WITHOUT),$(BOARD_MODULES)))
    MOD_ROOTS := default board
    MOD_LEGACY_BARRED := $(LEGACY_BARRED)
else ifneq ($(filter FEATURES,$(LEGACY_CLI)),)
    $(error MODULES replaces FEATURES; give one of them)
else
    $(call mod_root,modules,MODULES,$(MODULES))
    MOD_ROOTS := modules
    MOD_LEGACY_BARRED := $(if $(LEGACY_CLI),$(LEGACY_BARRED))
endif
$(call mod_root,with,WITH,$(WITH))
$(call mod_resolve,$(MOD_ROOTS) with,$(call mod_members,$(WITHOUT)) $(PLATFORM_WITHOUT) $(FS_OPT_IN_BARRED) $(filter-out $(WITH),$(filter-out $(PLATFORM_WITH),$(MOD_LEGACY_BARRED)) $(call mod_members,$(BOARD_WITHOUT))))
$(mod_report)

$(foreach m,$(mod_uncarried),$(warning module $m adapts to $(subst $(mod_space), or ,$(MOD_CARRIERS_$m)) and none is selected; it does nothing))
MOD_EXPLAIN := $(foreach m,$(MOD_SET),$(subst $(mod_space),~,$(call mod_chain,$m)))

# TODO: telnet is boxed by the shell split (step 9) and tesla by its twc/vehicle split; until then their sources build only when selected.
FEATURE_EXCLUDES := $(if $(filter telnet,$(MOD_SET)),,protocol/telnet/%)     $(if $(filter tesla_twc tesla_vehicle,$(MOD_SET)),$(if $(filter tesla_vehicle,$(MOD_SET)),,protocol/tesla/vehicle_%),protocol/tesla/%)
# urt builds driver/wpa for Windows only in unittest builds, and no other Windows build uses our Wi-Fi MAC.
ifeq ($(OS)/$(filter unittest,$(CONFIG)),windows/)
    FEATURE_EXCLUDES += driver/wifi_mac/%
endif

FEATURE_DFLAGS += $(addprefix $(VERSION_FLAG),$(MOD_SET))

ifeq ($(FRAMING_DIAGNOSTICS),1)
    FEATURE_DFLAGS += $(VERSION_FLAG)FramingDiagnostics
endif
