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
# box decides what it contributes. The set merges two lists:
# PLATFORM_MODULES, the drivers platforms/<platform>/platform.mk names and
# a board's board.mk edits, and APP_MODULES, the application: `full` unless
# the platform or the board names another. MODULES on the command line
# replaces the application list.
# =======================================================================

LEGACY_FLAGS := HEADLESS:shell MODBUS:modbus HTTP_CLIENT:http_client HTTP_FILESERVER:http_files IPV6:inet6 GATEWAY:gateway RDP:rdp SFP:sfp
legacy_set = $(filter command line environment file override,$(origin $1))
$(if $(call legacy_set,FEATURES),$(error FEATURES= was removed; use MODULES))
$(foreach f,$(LEGACY_FLAGS),$(if $(call legacy_set,$(firstword $(subst :, ,$f))),$(error $(subst :,= was removed; use WITH=,$f) or WITHOUT=$(lastword $(subst :, ,$f)))))
$(if $(call legacy_set,PLATFORM_WITHOUT),$(error PLATFORM_WITHOUT= was removed; a platform names its drivers in PLATFORM_MODULES in platforms/<platform>/platform.mk))
$(if $(call legacy_set,BOARD_WITHOUT),$(error BOARD_WITHOUT= was removed; a board.mk edits PLATFORM_MODULES))

ifndef BOARD
    platform_dirs := $(patsubst platforms/%/platform.mk,%,$(wildcard platforms/*/platform.mk))
    platform_dir := $(or $(filter $(subst -,,$(PLATFORM)),$(platform_dirs)),$(strip $(foreach d,$(platform_dirs),$(if $(filter $d%,$(subst -,,$(PLATFORM))),$d))),$(filter $(OS:ubuntu=linux),$(platform_dirs)))
    $(if $(word 2,$(platform_dir)),$(error PLATFORM=$(PLATFORM) matches several platform folders: $(platform_dir)))
    include $(addprefix platforms/,$(addsuffix /platform.mk,$(platform_dir)))
endif
APP_MODULES ?= full
ifeq ($(CONFIG),unittest)
    PLATFORM_MODULES += i2c spi gpio wpan ethernet sfp ble pcf85063 power_regulator $(if $(filter linux,$(OS)),littlefs)
endif

MOD_SELECTORS := MODULES WITH WITHOUT BOARD TINY
$(foreach v,MODULES WITH WITHOUT PLATFORM_MODULES APP_MODULES,$(foreach t,$($v),$(if $(findstring %,$t)$(findstring ?,$t)$(findstring !,$t),$(error $v: '$t' is not a module name))))

# urt backs EC crypto only with mbedTLS or Windows CNG; elsewhere ecdsa comes only when WITH or MODULES asks for it.
override MOD_WITHOUT := $(WITHOUT) $(if $(filter $(VERSION_FLAG)MbedTLS,$(DFLAGS))$(filter windows,$(OS))$(filter ecdsa,$(call mod_closure,$(WITH) $(if $(filter command line,$(origin MODULES)),$(MODULES)))),,ecdsa)
MOD_PLATFORM := $(if $(BOARD),BOARD=$(BOARD),PLATFORM=$(PLATFORM))
$(call mod_root,platform,platform $(MOD_PLATFORM),$(patsubst %,%?,$(patsubst %?,%,$(call mod_prune,$(PLATFORM_MODULES),$(MOD_WITHOUT)))))
ifneq ($(origin MODULES),command line)
    $(call mod_root,app,application $(MOD_PLATFORM),$(call mod_prune,$(APP_MODULES),$(MOD_WITHOUT)))
else
    $(call mod_root,app,MODULES,$(MODULES))
endif
$(call mod_root,with,WITH,$(WITH))
$(call mod_resolve,platform app with,$(MOD_WITHOUT))
$(mod_report)

$(foreach m,$(mod_uncarried),$(warning module $m adapts to $(subst $(mod_space), or ,$(MOD_CARRIERS_$m)) and none is selected; it does nothing))
MOD_EXPLAIN := $(foreach m,$(MOD_SET),$(subst $(mod_space),~,$(call mod_chain,$m)))

# TODO: telnet is boxed by the shell split (step 9) and tesla by its twc/vehicle split; until then their sources build only when selected.
FEATURE_EXCLUDES := $(if $(filter telnet,$(MOD_SET)),,protocol/telnet/%)     $(if $(filter tesla_twc tesla_vehicle,$(MOD_SET)),$(if $(filter tesla_vehicle,$(MOD_SET)),,protocol/tesla/vehicle_%),protocol/tesla/%)

FEATURE_DFLAGS += $(addprefix $(VERSION_FLAG),$(MOD_SET))

ifeq ($(FRAMING_DIAGNOSTICS),1)
    FEATURE_DFLAGS += $(VERSION_FLAG)FramingDiagnostics
endif
