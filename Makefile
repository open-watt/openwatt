# =======================================================================
# OpenWatt -- main build
#
# Platform/processor/toolchain config is shared with the URT submodule;
# see third_party/urt/platforms.mk for what it resolves: ARCH, OS, MARCH,
# MATTR, MABI, BUILDNAME, DFLAGS (triples + version flags), URT_SOURCES,
# BAREMETAL_DIR/SRCS/GCC/CFLAGS/LIBC/M/GCC, ESPRESSIF_*, XTENSA_*.
#
# This file is the consumer side: app sources, app config string-imports,
# linker scripts, vendor SDK paths, packaging (RouterOS containers,
# ESP-IDF firmware, .bin via objcopy).
# =======================================================================

# A failed recipe leaves no partial target behind; build.stamp relies on it.
.DELETE_ON_ERROR:

# No built-in rules: make would otherwise search them for every source file on every run.
.SUFFIXES:
%:: %,v
%:: RCS/%,v
%:: RCS/%
%:: s.%
%:: SCCS/s.%

URT_DIR    := third_party/urt
URT_SRCDIR := $(URT_DIR)/src

# Discover a board's standard board.mk before platform resolution. BOARD
# describes fitted hardware; PLATFORM describes the SoC/toolchain. An explicit
# PLATFORM wins over the board's default.
ifdef BOARD
    BOARD_MAKEFILES := $(wildcard platforms/*/boards/$(BOARD)/board.mk)
    ifeq ($(BOARD_MAKEFILES),)
        $(error Unknown BOARD='$(BOARD)')
    endif
    ifneq ($(words $(BOARD_MAKEFILES)),1)
        $(error Ambiguous BOARD='$(BOARD)': $(BOARD_MAKEFILES))
    endif
    BOARD_CONFIG_DIR := $(patsubst %/board.mk,%,$(BOARD_MAKEFILES))
    include $(BOARD_MAKEFILES)
    ifeq ($(BOARD_PLATFORM),)
        $(error BOARD='$(BOARD)' must declare BOARD_PLATFORM in $(BOARD_MAKEFILES))
    endif
    ifeq ($(BOARD_FLASH_SIZE),)
        $(error BOARD='$(BOARD)' must declare BOARD_FLASH_SIZE in $(BOARD_MAKEFILES))
    endif
    ifeq ($(BOARD_PSRAM_SIZE),)
        $(error BOARD='$(BOARD)' must declare BOARD_PSRAM_SIZE in $(BOARD_MAKEFILES))
    endif
    PLATFORM ?= $(BOARD_PLATFORM)
    CPU_HZ ?= $(BOARD_CPU_HZ)
endif

# Flash coredumps require both ESP-IDF support and a dedicated partition. Keep
# the feature opt-in so ordinary images retain all available storage.
COREDUMP ?= 0
ifeq ($(filter 0 1,$(COREDUMP)),)
    $(error COREDUMP must be 0 or 1)
endif
ifeq ($(COREDUMP),1)
    ifeq ($(filter esp32-s3 esp32-s31 esp32-c5 esp32-c6,$(PLATFORM)),)
        $(error COREDUMP=1 is supported only on PLATFORM=esp32-s3, esp32-s31, esp32-c5 or esp32-c6)
    endif
    BUILD_VARIANT_SUFFIX := _coredump
endif

# Deferred, and set before platforms.mk so its vendor compile rules see the final paths. A board
# bakes its system.conf into the D object, so boards need isolated outputs.
OBJDIR    = obj/$(BUILDNAME)$(if $(BOARD),_$(BOARD))_$(CONFIG)$(BUILD_VARIANT_SUFFIX)
TARGETDIR = bin/$(BUILDNAME)$(if $(BOARD),_$(BOARD))_$(CONFIG)$(BUILD_VARIANT_SUFFIX)

ifeq ($(PLATFORM),esp32-s2)
    TINY ?= 0
endif

ifneq ($(filter bk7231n bk7231t bk7238 ch32v307,$(PLATFORM)),)
    RAM_IMAGE ?= deflate
endif

# uRT writes this to build_id for a string import. Name exact tagged releases
# and keep other images identifiable by revision, even when built after a tag.
# Defer git until uRT collects build facts, so metadata-only goals stay cheap.
ifeq ($(origin BUILD_ID),undefined)
    BUILD_ID = $(shell $(if $(filter release,$(CONFIG)),git describe --exact-match --tags --dirty 2>/dev/null | grep -E '^[A-Za-z0-9._/-]+$$' ||) git describe --always --dirty --abbrev=12 --match='' 2>/dev/null || echo unknown)
endif

URT_NOBUILD_GOALS := explain-modules module-versions windows-props modlint release unittest routeros-clean bk7231-clean esp-monitor esp-check-isr
ESP_IDF_LLD := 1
ESP_XIP_SAVE_RESTORE := 1
include $(URT_DIR)/platforms.mk
include features.mk

ROUTERBOOT_ELF_CHECK := tools/check-routerboot-elf.py

ifeq ($(PLATFORM),ipq4018)
    ifndef BOARD_RUNTIME_BASE
        $(error PLATFORM=ipq4018 requires a RouterBOOT layout; use BOARD=hap-ac2)
    endif
    IPQ4018_LD := $(URT_DIR)/platforms/ipq4018/ipq4018.ld
    D_OUTPUT := $(OBJDIR)/openwatt.o
    DFLAGS := $(DFLAGS) -c
endif

ifeq ($(PLATFORM),ipq6010)
    ifndef ROUTERBOOT_LOAD_ADDRESS
        $(error PLATFORM=ipq6010 requires a RouterBOOT layout; use BOARD=hap-ax2)
    endif
    BAREMETAL_DIR := $(URT_SRCDIR)/urt/driver/ipq6010
    BAREMETAL_SRCS := start.S runtime-entry.S
    IPQ6010_LD := platforms/ipq6010/runtime.ld
    IPQ6010_LAYOUT := -Wl,--defsym=runtime_load_address=$(ROUTERBOOT_LOAD_ADDRESS),--defsym=runtime_load_bias=$(ROUTERBOOT_LOAD_BIAS) \
        -Wl,--defsym=runtime_readonly_block=$(ROUTERBOOT_FLASH_SNAPSHOT_BASE),--defsym=routerboot_hard_config_offset=$(ROUTERBOOT_HARD_CONFIG_OFFSET) \
        -Wl,--defsym=routerboot_hard_config_size=$(ROUTERBOOT_HARD_CONFIG_SIZE),--defsym=ddr_size=$(subst MB,M,$(BOARD_RAM_SIZE))
    D_OUTPUT := $(OBJDIR)/openwatt.o
endif

ifneq ($(BK_TUYA_UF_LIB),)
  ifneq ($(PLATFORM),bk7231n)
    $(error BK_TUYA_UF_LIB requires PLATFORM=bk7231n)
  endif
  BK_UF_ARCHIVE := $(if $(filter fs_tuya_uf,$(MOD_SET)),$(abspath $(BK_TUYA_UF_LIB)))
endif

ifneq ($(filter esp32%,$(PLATFORM)),)
    # LDC only compiles the OpenWatt object. ESP-IDF uses its own linker driver.
    DFLAGS := $(filter-out -gcc=%,$(DFLAGS))
endif

# A board's own version idents stay apart from VERSIONS, which a caller may set on the command line.
ifdef BOARD_VERSIONS
    board_comma := ,
    DFLAGS := $(DFLAGS) $(addprefix $(VERSION_FLAG),$(subst $(board_comma), ,$(BOARD_VERSIONS)))
endif

ifeq ($(COREDUMP),1)
    DFLAGS := $(DFLAGS) $(VERSION_FLAG)CoreDump
endif

# =======================================================================
# Paths and names
# =======================================================================

SRCDIR := src
TARGETNAME := openwatt

ifeq ($(CONFIG),unittest)
    TARGETNAME := $(TARGETNAME)_test
endif

# OBJDIR/TARGETDIR and the vendor.mk import come from platforms.mk.
DEPFILE    = $(OBJDIR)/$(TARGETNAME).d

ifeq ($(OS),windows)
    TARGET = $(TARGETDIR)/$(TARGETNAME).exe
else
    TARGET = $(TARGETDIR)/$(TARGETNAME)
endif

# =======================================================================
# Sources (URT_SOURCES already populated by platforms.mk)
# =======================================================================

# Filesystem enumeration order affects the link layout and packed firmware size.
ifneq ($(URT_BUILDING),)
    APP_SOURCES := $(filter-out $(SRCDIR)/main.d $(addprefix $(SRCDIR)/,$(FEATURE_EXCLUDES)),$(call urt_find_d,$(SRCDIR)))
endif
ifeq ($(PLATFORM),bk7231n)
    # Keep the router and protocols together, and group OpenWatt and uRT drivers.
    MANAGER_SOURCES := $(filter $(SRCDIR)/manager/%,$(APP_SOURCES))
    NETWORK_SOURCES := $(filter $(SRCDIR)/router/% $(SRCDIR)/protocol/%,$(APP_SOURCES))
    DRIVER_SOURCES := $(filter $(SRCDIR)/driver/% $(URT_SRCDIR)/urt/driver/%,$(APP_SOURCES) $(URT_SOURCES))
    SOURCES := $(SRCDIR)/main.d $(sort $(MANAGER_SOURCES)) $(sort $(NETWORK_SOURCES)) \
        $(sort $(filter-out $(MANAGER_SOURCES) $(NETWORK_SOURCES) $(DRIVER_SOURCES),$(APP_SOURCES))) \
        $(sort $(DRIVER_SOURCES)) $(sort $(filter-out $(DRIVER_SOURCES),$(URT_SOURCES)))
else
    SOURCES := $(SRCDIR)/main.d $(sort $(APP_SOURCES)) $(sort $(URT_SOURCES))
endif

DFLAGS := $(DFLAGS) $(FEATURE_DFLAGS)

OW_LFS_DIR := third_party/littlefs
ifneq ($(filter fs_littlefs,$(MOD_SET)),)
  OW_FS_OBJS := $(addprefix $(OBJDIR)/driver_fs/,littlefs_glue.o lfs.o lfs_util.o)
  ifeq ($(CONFIG)/$(OS),unittest/linux)
    OW_FS_CC := cc $(if $(filter x86,$(ARCH)),-m32) -O1 -I$(OW_LFS_DIR) -DLFS_NO_DEBUG -DLFS_NO_WARN -DLFS_NO_ERROR
    SOURCES += $(OW_FS_OBJS)
  else ifeq ($(OS),baremetal)
    OW_FS_CC = $(BAREMETAL_GCC) $(BAREMETAL_CFLAGS) $(BAREMETAL_SPECS) -ffreestanding -Os -ffunction-sections -fdata-sections -I$(OW_LFS_DIR) -DLFS_NO_DEBUG -DLFS_NO_WARN -DLFS_NO_ERROR
    VENDOR_OBJS += $(OW_FS_OBJS)
  else
    OW_FS_OBJS :=
  endif
endif

ifneq ($(filter fs_fatfs,$(MOD_SET)),)
  OW_FATFS_DIR := third_party/fatfs
  OW_FATFS_OBJS := $(addprefix $(OBJDIR)/fatfs/,ff.o ffunicode.o fatfs_glue.o $(if $(filter linux ubuntu,$(OS)),fatfs_image.o))
  OW_FATFS_HEADERS := $(addprefix $(OW_FATFS_DIR)/,ff.h ffconf.h diskio.h)
  ifeq ($(OS),baremetal)
    OW_FATFS_CC = $(BAREMETAL_GCC) $(BAREMETAL_CFLAGS) $(BAREMETAL_SPECS) -ffreestanding -Os -ffunction-sections -fdata-sections -I$(OW_FATFS_DIR)
    VENDOR_OBJS += $(OW_FATFS_OBJS)
  else ifneq ($(filter linux ubuntu,$(OS)),)
    OW_FATFS_CC := $(CC) $(if $(filter x86,$(ARCH)),-m32) $(CPPFLAGS) $(CFLAGS) -Os -I$(OW_FATFS_DIR)
    SOURCES += $(OW_FATFS_OBJS)
  else
    OW_FATFS_OBJS :=
  endif
endif

# Allocation lifetime profiler (urt.mem.profile): logs an event per
# allocation for host-side analysis; ~50 bytes of target state.
ifeq ($(ALLOC_PROFILE),1)
    DFLAGS := $(DFLAGS) $(VERSION_FLAG)AllocProfile
endif

# Allocation recorder (urt.mem.profile.record): keeps a live table so the
# target can answer "what has leaked" by itself, at the cost of the table.
ifeq ($(ALLOC_TRACKING),1)
    DFLAGS := $(DFLAGS) $(VERSION_FLAG)AllocTracking
endif

ifeq ($(COMPILER),ldc)
  ifneq ($(CONFIG),unittest)
  ifneq ($(URT_BUILDING),)
    # Make counts literal parentheses inside $(shell), even when quoted.
    lparen := (
    MODULE_CTORS := $(shell grep -rlE '(^|[^_[:alnum:]])static[[:space:]]+~?this[[:space:]]*[$(lparen)]' \
        $(SRCDIR) $(URT_SRCDIR) --include=*.d 2>/dev/null)
    ifneq ($(MODULE_CTORS),)
      $(error --fno-moduleinfo would silently skip module ctors declared in: $(MODULE_CTORS))
    endif
    CTOR_SCAN_OK := $(shell grep -rl 'module urt.typereg;' $(URT_SRCDIR) --include=*.d 2>/dev/null)
    ifneq ($(CTOR_SCAN_OK),)
      DFLAGS := $(DFLAGS) --fno-moduleinfo
      ifeq ($(NOEXCEPTIONS),1)
        DFLAGS := $(DFLAGS) --fno-rtti
      endif
    endif
  endif
  endif
endif


# Linux builds without the in-tree IP stack drive the kernel data plane directly.
ifeq ($(OS),linux)
  ifneq ($(USE_INTERNAL_IP_STACK),1)
    DFLAGS := $(DFLAGS) $(VERSION_FLAG)KernelMirror
  endif

  # WiFi backend selection. Default: kernel (nl80211 + the in-process WPA
  # supplicant/authenticator). Override to fall back to the external daemons,
  # independently for STA and AP, e.g. WIFI_AP_BACKEND=hostapd.
  WIFI_STA_BACKEND ?= kernel
  WIFI_AP_BACKEND  ?= kernel
  ifeq ($(WIFI_STA_BACKEND),kernel)
    DFLAGS := $(DFLAGS) $(VERSION_FLAG)WifiStaKernel
  else
    DFLAGS := $(DFLAGS) $(VERSION_FLAG)WifiStaDaemon
  endif
  ifeq ($(WIFI_AP_BACKEND),kernel)
    DFLAGS := $(DFLAGS) $(VERSION_FLAG)WifiApKernel
  else
    DFLAGS := $(DFLAGS) $(VERSION_FLAG)WifiApDaemon
  endif
endif

# =======================================================================
# App-specific compiler flags
#
# platforms.mk added URT's -I and all platform/version flags. Here we add
# the app source dir as both an import root (-I) and a string-import root
# (-J), then per-platform string-import dirs for runtime config.
# =======================================================================

ifeq ($(COMPILER),ldc)
    DFLAGS := $(DFLAGS) -I $(SRCDIR) -J $(SRCDIR)
else ifeq ($(COMPILER),dmd)
    # On Windows, prepend our self-contained __importc_builtins.di shadow to
    # work around druntime's MSVC-specific va_list handling.
    ifeq ($(OS),windows)
        DFLAGS := -I=third_party/dmd $(DFLAGS)
    endif
    DFLAGS := $(DFLAGS) -I=$(SRCDIR) -J=$(SRCDIR)
endif

# Per-platform string-import dirs (app config for embedded targets)
ifdef BOARD_CONFIG_DIR
    ifeq ($(wildcard $(BOARD_CONFIG_DIR)/system.conf),)
        $(error BOARD='$(BOARD)' is missing $(BOARD_CONFIG_DIR)/system.conf)
    endif
    CONF_DIR := $(BOARD_CONFIG_DIR)
else ifeq ($(PLATFORM),esp32)
    CONF_DIR := platforms/esp32
else ifeq ($(PLATFORM),esp32-s2)
    CONF_DIR := platforms/esp32s2
else ifeq ($(PLATFORM),esp32-s3)
    CONF_DIR := platforms/esp32s3
else ifeq ($(PLATFORM),esp32-s31)
    CONF_DIR := platforms/esp32s31
else ifeq ($(PLATFORM),esp32-c2)
    CONF_DIR := platforms/esp32c2
else ifeq ($(PLATFORM),esp32-c3)
    CONF_DIR := platforms/esp32c3
else ifeq ($(PLATFORM),esp32-c5)
    CONF_DIR := platforms/esp32c5
else ifeq ($(PLATFORM),esp32-c6)
    CONF_DIR := platforms/esp32c6
else ifeq ($(PLATFORM),esp32-h2)
    CONF_DIR := platforms/esp32h2
else ifeq ($(PLATFORM),esp32-p4)
    CONF_DIR := platforms/esp32p4
else ifeq ($(PLATFORM),esp32-p4x)
    CONF_DIR := platforms/esp32p4x
else ifeq ($(PLATFORM),rtl8720)
    CONF_DIR := platforms/rtl8720
else ifeq ($(PLATFORM),bk7258)
    CONF_DIR := platforms/bk7258
else ifeq ($(PLATFORM),bk7239n)
    CONF_DIR := platforms/bk7239n
else ifeq ($(PLATFORM),mt7621)
    CONF_DIR := platforms/mt7621
else ifeq ($(PLATFORM),ch32v307)
    CONF_DIR := platforms/ch32
else ifdef STM32_VARIANT
    CONF_DIR := platforms/stm32
endif

ifeq ($(PLATFORM),bl808)
    CONF_DIR := platforms/bl808_m0
endif
ifeq ($(PLATFORM),bl808_d0)
    CONF_DIR := platforms/bl808_d0
endif
ifeq ($(PLATFORM),bl618)
    CONF_DIR := platforms/bl618
endif
ifneq ($(filter rp2040 rp2350,$(PLATFORM)),)
    CONF_DIR := platforms/$(PLATFORM)
endif
ifneq ($(filter bk7231n bk7231t,$(PLATFORM)),)
    BK_PLATFORM_DIR := platforms/bk7231
    CONF_DIR := $(BK_PLATFORM_DIR)/$(PLATFORM)
endif

# system.conf and default.conf are string-imported into the D object, so they are
# real prerequisites: without this an edit to either silently yields a stale binary.
ifdef CONF_DIR
    DFLAGS := $(DFLAGS) -J $(CONF_DIR)
    CONF_SOURCES := $(wildcard $(CONF_DIR)/system.conf $(CONF_DIR)/default.conf)
    ifeq ($(BOARD),hap-ac2)
        CONF_SOURCES += $(CONF_DIR)/radios.conf $(CONF_DIR)/lan.conf
        ifneq ($(filter wifi_radio,$(MOD_SET)),)
            AC2_RADIO_DIR := platforms/ipq4018/vendor/hap-ac2
            DFLAGS += -J $(AC2_RADIO_DIR)
            CONF_SOURCES += $(AC2_RADIO_DIR)/firmware-5.bin $(AC2_RADIO_DIR)/lzor-dictionary.bin
        endif
    endif
endif

# RouterOS marker adds the container tarball as a build artefact
ifeq ($(PLATFORM),routeros)
    ROUTEROS_BUILD = 1
endif

ifeq ($(CONFIG),unittest)
    DFLAGS := $(DFLAGS) -unittest
endif

# =======================================================================
# Linker scripts and vendor SDK wiring (per-platform memory maps + blobs)
#
# platforms.mk wired BAREMETAL_DIR/SRCS/GCC/CFLAGS/LIBC/M/GCC. We add the
# app linker script and any vendor blob libs here.
# =======================================================================

ifdef BAREMETAL_DIR
  # Linker scripts live in URT's platforms/ tree (canonical, shared with
  # URT-side unittest builds).
  URT_PLATFORMS := $(URT_DIR)/platforms
  ifeq ($(PLATFORM),bl808)
    BAREMETAL_LD := $(URT_PLATFORMS)/bl808_m0/bl808_m0.ld
  else ifeq ($(PLATFORM),bl808_d0)
    BAREMETAL_LD := $(URT_PLATFORMS)/bl808_d0/bl808_d0.ld
  else ifeq ($(PLATFORM),bl618)
    BAREMETAL_LD := $(URT_PLATFORMS)/bl618/bl618.ld
  else ifneq ($(filter $(BK7231_PLATFORMS),$(PLATFORM)),)
    BAREMETAL_LD := $(URT_PLATFORMS)/bk7231/$(PLATFORM).ld
  else ifeq ($(PLATFORM),rtl8720)
    BAREMETAL_LD := $(URT_PLATFORMS)/ameba/rtl8720.ld
  else ifeq ($(PLATFORM),bk7258)
    BAREMETAL_LD := $(URT_PLATFORMS)/bk7258/bk7258.ld
  else ifeq ($(PLATFORM),bk7239n)
    BAREMETAL_LD := $(URT_PLATFORMS)/bk7239n/bk7239n.ld
  else ifeq ($(PLATFORM),ch32v307)
    BAREMETAL_LD := $(CH32_LD)
  else ifneq ($(filter rp2040 rp2350,$(PLATFORM)),)
    BAREMETAL_LD := $(URT_PLATFORMS)/rp2/rp2.ld
  else ifeq ($(PLATFORM),mt7621)
    BAREMETAL_LD := $(URT_PLATFORMS)/mt7621/mt7621.ld
    BOARD_RAM_SIZE ?= 64MB
    DFLAGS := $(DFLAGS) -L--defsym=__ram_size=$(BOARD_RAM_SIZE:MB=M)
  else ifdef STM32_VARIANT
    BAREMETAL_LD := $(STM32_LD)
  endif

  # uRT exposes no filesystem partition here unless the board reserves a flash window for one.
  ifneq ($(filter rtl8720 bk7258 bk7239n rp2040 rp2350,$(PLATFORM)),)
    ifdef BOARD_FS_START
      DFLAGS := $(DFLAGS) -L--defsym=__filesystem_start=$(BOARD_FS_START) -L--defsym=__filesystem_end=$(BOARD_FS_END)
    endif
    ifdef BOARD_UPDATE_START
      DFLAGS := $(DFLAGS) -L--defsym=__update_start=$(BOARD_UPDATE_START) -L--defsym=__update_end=$(BOARD_UPDATE_END)
    endif
  endif

  ifdef BAREMETAL_LD
    DFLAGS := $(DFLAGS) -L-T$(BAREMETAL_LD)
    ifeq ($(CONFIG)/$(COMPILER),release/ldc)
      # Use --keep-unique for functions whose addresses serve as identities.
      DFLAGS += --addrsig -L--icf=all
    endif
  endif

  ifneq ($(filter bk7231n bk7238,$(PLATFORM)),)
    include platforms/bk7231/radio.mk
  endif

  # BK7231T: link vendor runtime, drivers and WiFi/BLE blobs
  ifeq ($(PLATFORM),bk7231t)
    BK_SDK_ROOT  ?= ../OpenBK7231T_App
    BK_BEKEN_LIB := $(BK_PLATFORM_DIR)/build/$(PLATFORM)/libbeken.a
    BK_BLOB_DIR := $(BK_SDK_ROOT)/sdk/OpenBK7231T/platforms/bk7231t/bk7231t_os/beken378/lib
    DFLAGS := $(DFLAGS) -L$(BK_BEKEN_LIB) -L$(BK_BLOB_DIR)/librwnx.a -L$(BK_BLOB_DIR)/libble.a
  endif
endif

# =======================================================================
# Compile command (response-file form to dodge Windows' 8191-char limit)
# =======================================================================

RSPFILE := $(OBJDIR)/sources.rsp

ifeq ($(COMPILER),ldc)
    COMPILE_CMD = "$(DC)" $(DFLAGS) -of$(or $(D_OUTPUT),$(TARGET)) -od$(OBJDIR) -deps=$(DEPFILE) $(BAREMETAL_OBJS) $(VENDOR_OBJS) @$(RSPFILE)
else
    COMPILE_CMD = "$(DC)" $(DFLAGS) -of$(TARGET) -od$(OBJDIR) -makedeps @$(RSPFILE) > $(DEPFILE)
endif

# Note: LDC's -deps format is its own (D module deps), not Make-compatible --
# so we don't `-include $(DEPFILE)`; full rebuild on file changes.

# =======================================================================
# Build rules
# =======================================================================

# Bare-metal startup files (compiled with cross-GCC)

ifdef BAREMETAL_DIR
BAREMETAL_OBJS := $(patsubst %.s,$(OBJDIR)/%.o,$(patsubst %.S,$(OBJDIR)/%.o,$(patsubst %.c,$(OBJDIR)/%.o,$(BAREMETAL_SRCS))))
BAREMETAL_CFLAGS := $(BAREMETAL_CFLAGS) -ffreestanding -O2

$(OBJDIR)/%.o: $(BAREMETAL_DIR)/%.S
	@mkdir -p $(OBJDIR)
	$(BAREMETAL_GCC) $(BAREMETAL_CFLAGS) -c -o $@ $<

$(OBJDIR)/%.o: $(BAREMETAL_DIR)/%.c
	@mkdir -p $(OBJDIR)
	$(BAREMETAL_GCC) $(BAREMETAL_CFLAGS) -c -o $@ $<

$(OBJDIR)/%.o: $(BAREMETAL_DIR)/%.s
	@mkdir -p $(OBJDIR)
	$(BAREMETAL_GCC) $(BAREMETAL_CFLAGS) -c -o $@ $<
endif

ifdef OW_FS_OBJS
$(OBJDIR)/driver_fs/%.o: $(SRCDIR)/driver/fs/%.c
	@mkdir -p $(@D)
	$(OW_FS_CC) -c -o $@ $<

$(OBJDIR)/driver_fs/%.o: $(OW_LFS_DIR)/%.c
	@mkdir -p $(@D)
	$(OW_FS_CC) -c -o $@ $<
endif

ifdef OW_FATFS_OBJS
$(OBJDIR)/fatfs/%.o: $(SRCDIR)/driver/fs/%.c $(OW_FATFS_HEADERS)
	@mkdir -p $(@D)
	$(OW_FATFS_CC) -c -o $@ $<

$(OBJDIR)/fatfs/%.o: $(OW_FATFS_DIR)/%.c $(OW_FATFS_HEADERS)
	@mkdir -p $(@D)
	$(OW_FATFS_CC) -c -o $@ $<
endif

# -- Main target -------------------------------------------------------

ifeq ($(PLATFORM),bl618)
  BL618_RF_BIN := $(OBJDIR)/rf_profile.bin
  BAREMETAL_OBJS += $(OBJDIR)/rf_profile.o
  ifneq ($(BL618_RADIO_PROBE_LIBS),)
    DFLAGS += $(VERSION_FLAG)BL618RadioProbe $(BL618_RADIO_PROBE_FLAGS)
    DFLAGS += -L--start-group $(addprefix -L,$(BL618_RADIO_PROBE_LIBS)) -L--end-group
  endif
  ifeq ($(BL618_WIFI_ADAPTER),1)
    ifeq ($(and $(BL618_RADIO_PROBE_LIBS),$(BL618_RADIO_FRAME_OBJ)),)
      $(error BL618_WIFI_ADAPTER requires the probe archives and frame I/O object)
    endif
    DFLAGS += $(VERSION_FLAG)BL618WifiAdapter -L--wrap=tcpip_input
    BAREMETAL_OBJS += $(BL618_RADIO_FRAME_OBJ)
    ifeq ($(BL618_WIFI_TRACE),1)
      DFLAGS += $(VERSION_FLAG)BL618WifiTrace
    endif
  endif
endif

BUILD_STAMP = $(OBJDIR)/build.stamp
# Replaces $(1) with "$$tmp" when the content differs; a concurrent build may publish the same content.
publish_tmp = { cmp -s "$$tmp" "$(1)" || mv -f "$$tmp" "$(1)" || cmp -s "$$tmp" "$(1)"; }; s=$$?; rm -f "$$tmp"; exit $$s
make_escape = $(subst $(HASH_SIGN),$$(HASH_SIGN),$(subst $$,$$$$,$(1)))

# Host-side image footprint report, run straight from source by rdmd.
# The project ldc2.conf drops the default libraries, so the LDC path restores them.
ifeq ($(COMPILER),ldc)
    ldc_binstats = rdmd --compiler=$(1)ldmd2 -defaultlib=phobos2-ldc,druntime-ldc -L-L$(1)../lib tools/binstats.d
    BINSTATS = $(call ldc_binstats,$(dir $(if $(findstring /,$(DC)),$(DC),$(shell p=$$(command -v $(DC)); cygpath -m "$$p" 2>/dev/null || echo "$$p"))))
else ifeq ($(COMPILER),gdc)
    BINSTATS := rdmd --compiler=gdmd tools/binstats.d
else
    BINSTATS := rdmd --compiler=$(DC) tools/binstats.d
endif
MODLINT_RUN ?= dmd -run
BINSTATS_LEDGER = $(if $(filter release,$(CONFIG)),--ledger "$$("$(DC)" --version 2>/dev/null | head -1)" --commit "$$(git rev-parse --short HEAD 2>/dev/null || echo -)" --date "$$(date +%F)")
BINSTATS_IMAGE := $(if $(filter bl808_d0,$(PLATFORM)),d0fw.bin,$(if $(filter bl618 $(BK7231_PLATFORMS) rp2040 rp2350 stm32% ch32v307,$(PLATFORM)),fw.bin))
ifneq ($(filter mt7621 ipq4018 ipq6010,$(PLATFORM)),)
    BINSTATS_IMAGE := kernel
endif

ifeq ($(PLATFORM),rtl8720)
    EXTRA_ARTEFACTS := $(TARGETDIR)/km4_image2.bin
endif
ifneq ($(filter bk7258 bk7239n,$(PLATFORM)),)
    EXTRA_ARTEFACTS := $(TARGETDIR)/app.bin
    ifeq ($(PLATFORM),bk7239n)
    ifdef BOARD_UPDATE_START
        EXTRA_ARTEFACTS := $(EXTRA_ARTEFACTS) $(TARGETDIR)/openwatt.rbl
    endif
    endif
endif
ifneq ($(filter rp2040 rp2350,$(PLATFORM)),)
    EXTRA_ARTEFACTS := $(TARGETDIR)/fw.uf2
endif
BK_PACK_PYTHON ?= python3
ifneq ($(filter bk7231n bk7238,$(PLATFORM)),)
    BK_IMAGE_TOOL := tools/pack_bk7231n.py
    BK_IMAGE_STAMP := $(TARGETDIR)/.$(PLATFORM)-images
    EXTRA_ARTEFACTS := $(TARGETDIR)/openwatt.bin $(TARGETDIR)/openwatt.rbl
endif
BL808_IMAGE_TOOL := $(URT_DIR)/tools/bl808_image.py
# D0=0 leaves out the D0 expansion core: the image carries an empty payload and D0 stays halted.
D0 ?= 1
ifeq ($(PLATFORM),bl808)
    ifeq ($(D0),1)
        D0_PAYLOAD := bin/bl808_d0_$(CONFIG)$(BUILD_VARIANT_SUFFIX)/d0fw.bin
    endif
    EXTRA_ARTEFACTS := $(TARGETDIR)/fw.bin
endif
ifeq ($(ROUTEROS_BUILD),1)
    EXTRA_ARTEFACTS := $(TARGETDIR)/openwatt.tar
endif

ifneq ($(filter ipq4018 ipq6010,$(PLATFORM)),)
    EXTRA_ARTEFACTS := $(TARGETDIR)/kernel
endif

ifdef AC2_RADIO_DIR
    EXTRA_ARTEFACTS += $(TARGETDIR)/LICENSE.QualcommAtheros-ath10k
endif

.PHONY: build
build: $(TARGET) $(EXTRA_ARTEFACTS)

ifdef AC2_RADIO_DIR
$(TARGETDIR)/LICENSE.QualcommAtheros-ath10k: $(AC2_RADIO_DIR)/LICENSE.QualcommAtheros-ath10k | $(TARGET)
	cp $< $@
endif

ifeq ($(PLATFORM),rtl8720)
$(TARGETDIR)/km4_image2.bin: $(TARGET) $(URT_DIR)/tools/pack_amebad.py $(BOARD_MAKEFILES)
	python3 $(URT_DIR)/tools/pack_amebad.py arm-none-eabi-objcopy $< $@ $(BOARD_KM4_BYTES)
	-@$(BINSTATS) "$<" --image "$@" $(BINSTATS_LEDGER)
endif

ifneq ($(filter bk7258 bk7239n,$(PLATFORM)),)
$(TARGETDIR)/app.bin: $(TARGET) $(URT_DIR)/tools/pack_bk7258.py $(BOARD_MAKEFILES)
	python3 $(URT_DIR)/tools/pack_bk7258.py arm-none-eabi-objcopy $< $@ $(BOARD_APP_BYTES)
	-@$(BINSTATS) "$<" --image "$@" $(BINSTATS_LEDGER)

$(TARGETDIR)/openwatt.rbl: $(TARGETDIR)/app.bin tools/pack_bk7239n.py $(BOARD_MAKEFILES)
	$(BK_PACK_PYTHON) tools/pack_bk7239n.py $< $@ $(BOARD_UPDATE_START) $(BOARD_UPDATE_END)
endif

ifeq ($(PLATFORM),ipq4018)
IPQ4018_DIR := platforms/ipq4018
.PHONY: check
check: build

$(TARGET): $(IPQ4018_LD) $(BOARD_MAKEFILES)

$(OBJDIR)/runtime.bin: $(TARGET)
	$(BAREMETAL_GCC:-gcc=-objcopy) -O binary $< $@

$(OBJDIR)/netboot.o: $(IPQ4018_DIR)/netboot.S $(OBJDIR)/runtime.bin
	$(BAREMETAL_GCC) $(BAREMETAL_CFLAGS) -DPAYLOAD='"$(OBJDIR)/runtime.bin"' -c -o $@ $<

$(TARGETDIR)/kernel: $(OBJDIR)/netboot.o $(IPQ4018_DIR)/routerboot.ld $(ROUTERBOOT_ELF_CHECK)
	$(BAREMETAL_GCC:-gcc=-ld) --build-id=none --no-warn-rwx-segments -s -z max-page-size=4096 --defsym=runtime_base=$(BOARD_RUNTIME_BASE) --defsym=runtime_scratch='$(BOARD_RUNTIME_BASE)+$(BOARD_RUNTIME_RAM_SIZE)-4096' -T $(IPQ4018_DIR)/routerboot.ld -o $@ $<
	python3 $(ROUTERBOOT_ELF_CHECK) $@ 0
endif

ifeq ($(PLATFORM),ipq6010)
.PHONY: check
check: build

$(TARGET): $(IPQ6010_LD) $(BOARD_MAKEFILES)

$(TARGETDIR)/kernel: $(TARGET) $(ROUTERBOOT_ELF_CHECK)
	$(BAREMETAL_GCC:-gcc=-objcopy) --strip-all $< $@
	python3 $(ROUTERBOOT_ELF_CHECK) $@ $(ROUTERBOOT_LOAD_ADDRESS)
endif

ifeq ($(PLATFORM),bl618)
$(BL618_RF_BIN): platforms/bl618/m0p-rf.dts tools/bl618-rf-profile.py
	@mkdir -p $(OBJDIR)
	python3 tools/bl618-rf-profile.py $< $@

$(OBJDIR)/rf_profile.o: $(BL618_RF_BIN) Makefile
	printf '%s\n' '.section .rftlv,"a",@progbits' '.incbin "$<"' | \
		$(BAREMETAL_GCC) $(BAREMETAL_CFLAGS) -x assembler -c -o $@ -
endif

.PHONY: module-versions windows-props modlint
module-versions:
	@echo '$(subst $(mod_space),;,$(strip $(MOD_SET)))'

windows-props:
	@v="$$(unset $(MOD_SELECTORS); MAKEFLAGS= MAKEOVERRIDES= "$(MAKE)" --no-print-directory -s PLATFORM=windows OS=windows ARCH=x86_64 COMPILER=dmd MODULES=full module-versions)" && \
	printf '%s\n' '<?xml version="1.0" encoding="utf-8"?>' '<!-- Generated by `make windows-props` from modules.mk; do not edit. -->' \
		'<Project xmlns="http://schemas.microsoft.com/developer/msbuild/2003">' '  <ItemDefinitionGroup>' '    <DCompile>' \
		"      <VersionIdentifiers>$$v;%(VersionIdentifiers)</VersionIdentifiers>" '    </DCompile>' '  </ItemDefinitionGroup>' '</Project>' > build/windows.props

modlint:
	$(MODLINT_RUN) tools/modlint.d

.PHONY: explain-modules
explain-modules:
	$(mod_explain)@:

$(TARGET): $(SOURCES) $(CONF_SOURCES) $(BAREMETAL_OBJS) $(VENDOR_OBJS) $(BAREMETAL_LD) $(BAREMETAL_LD_DEPS) $(BUILD_CONFIG_DIR)/build_id $(BK_BEKEN_LIB) $(BEKEN_LIBS) $(if $(RAM_IMAGE),$(RAM_IMAGE_PACKER))
# Through the environment: native Windows make truncates a recipe line past 8K and collapses its backslashes.
$(TARGET): export OW_SOURCES := $(SOURCES)
$(TARGET): export OW_STAMP_FLAGS = $(call make_escape,$(BUILD_FLAGS))
$(TARGET): export OW_STAMP_SOURCES = $(call make_escape,$(SOURCES))

ifdef D0_PAYLOAD
# D0 is its own build; its make decides whether anything needs relinking.
.PHONY: $(D0_PAYLOAD)
$(D0_PAYLOAD):
	@$(MAKE) --no-print-directory PLATFORM=bl808_d0 CONFIG=$(CONFIG)
endif

ifeq ($(PLATFORM),bl808)
# Rebuilt every time, so a change of D0= never leaves the other image behind.
.PHONY: $(TARGETDIR)/fw.bin
$(TARGETDIR)/fw.bin: $(TARGET) $(D0_PAYLOAD) $(BL808_IMAGE_TOOL)
	cp $(TARGETDIR)/m0fw.bin $@
	python3 $(BL808_IMAGE_TOOL) append --nm $(BAREMETAL_NM) $(TARGET) $@ $(D0_PAYLOAD)
	-@$(BINSTATS) $(TARGET) --image $@ $(BINSTATS_LEDGER)
endif

ifneq ($(filter rp2040 rp2350,$(PLATFORM)),)
$(TARGETDIR)/fw.uf2: $(TARGET)
	@if command -v picotool >/dev/null 2>&1; then picotool uf2 convert -t elf $< $@; else rm -f $@; echo "picotool not found; no UF2 produced"; fi
endif

# The part must already sit in its ROM DFU bootloader: BOOT0 at reset, the board's DFU button,
# or `/system/reboot bootloader=1`. DFU_ARGS picks one device when several are attached.
ifdef STM32_VARIANT
.PHONY: stm32-flash
stm32-flash: build
	dfu-util -a 0 -s 0x08000000:leave $(DFU_ARGS) -D $(TARGETDIR)/fw.bin
endif

# -- BK7231 SDK build (must come after $(TARGET) so it doesn't become default goal)

ifeq ($(PLATFORM),bk7231t)
.PHONY: bk7231-sdk bk7231-clean

bk7231-sdk:
	$(MAKE) -C $(BK_PLATFORM_DIR) PLATFORM=$(PLATFORM) $(if $(BK_SDK_ROOT),BK_SDK_ROOT=$(abspath $(BK_SDK_ROOT)))

bk7231-clean:
	$(MAKE) -C $(BK_PLATFORM_DIR) clean

$(BK_BEKEN_LIB): bk7231-sdk
endif

ifneq ($(filter bk7231n bk7238,$(PLATFORM)),)
$(TARGETDIR)/fw.bin: $(TARGET) $(RAM_IMAGE_PACKER)
	arm-none-eabi-objcopy -O binary -R .bss -R .tbss -R '.tbss.*' -R .ARM.attributes -R '.debug*' $< $@.tmp
	python3 $(RAM_IMAGE_PACKER) --nm $(BAREMETAL_NM) --format $(RAM_IMAGE) $< $@.tmp
	mv -f $@.tmp $@
	-@$(BINSTATS) $(TARGET) --image $@ $(BINSTATS_LEDGER)

# Share one recipe even on GNU Make versions without grouped targets.
$(EXTRA_ARTEFACTS): | $(BK_IMAGE_STAMP) ;

ifneq ($(words $(wildcard $(EXTRA_ARTEFACTS))),2)
.PHONY: beken-repack
$(BK_IMAGE_STAMP): beken-repack
endif

$(BK_IMAGE_STAMP): $(TARGETDIR)/fw.bin $(BK_IMAGE_TOOL)
	$(BK_PACK_PYTHON) $(BK_IMAGE_TOOL) $(if $(filter bk7238,$(PLATFORM)),--board bk7238) $(TARGETDIR)/fw.bin $(TARGETDIR)/openwatt.bin $(TARGETDIR)/openwatt.rbl
	@echo packed > "$@"
endif

$(TARGET):
	mkdir -p $(OBJDIR) $(TARGETDIR)
	@tmp=$$(mktemp "$(RSPFILE).XXXXXX") && echo $$OW_SOURCES > "$$tmp" && $(call publish_tmp,$(RSPFILE))
	$(COMPILE_CMD)
ifeq ($(PLATFORM),bl808)
	riscv64-unknown-elf-objcopy -O binary $(TARGET) $(TARGETDIR)/m0fw.bin
endif
ifeq ($(PLATFORM),bl808_d0)
	python3 $(BL808_IMAGE_TOOL) pack $(TARGET) $(TARGETDIR)/d0fw.bin
endif
ifneq ($(filter bl618 ch32v307,$(PLATFORM)),)
	riscv64-unknown-elf-objcopy -O binary $(TARGET) $(TARGETDIR)/fw.bin
endif
ifeq ($(PLATFORM),ch32v307)
	python3 $(RAM_IMAGE_PACKER) --nm $(BAREMETAL_NM) --format $(RAM_IMAGE) $(TARGET) $(TARGETDIR)/fw.bin
endif
ifeq ($(PLATFORM),bk7231t)
	arm-none-eabi-objcopy -O binary -R .bss -R .tbss -R '.tbss.*' -R .ARM.attributes -R '.debug*' $(TARGET) $(TARGETDIR)/fw.bin
	python3 $(RAM_IMAGE_PACKER) --nm $(BAREMETAL_NM) --format $(RAM_IMAGE) $(TARGET) $(TARGETDIR)/fw.bin
endif
ifneq ($(filter rp2040 rp2350 stm32%,$(PLATFORM)),)
	arm-none-eabi-objcopy -O binary -R .bss -R .tbss -R '.tbss.*' -R .ARM.attributes -R '.debug*' $(TARGET) $(TARGETDIR)/fw.bin
endif
ifeq ($(PLATFORM),ipq4018)
	$(BAREMETAL_GCC) $(BAREMETAL_CFLAGS) --specs=picolibc.specs -nostartfiles -Wl,--gc-sections,--build-id=none,--no-warn-rwx-segments \
	    -Wl,--defsym=runtime_base=$(BOARD_RUNTIME_BASE),--defsym=runtime_ram_size='$(BOARD_RUNTIME_RAM_SIZE)',--defsym=ddr_size=$(subst MB,M,$(BOARD_RAM_SIZE)) -T $(IPQ4018_LD) \
	    -o $@ $(BAREMETAL_OBJS) $(D_OUTPUT) $(VENDOR_OBJS) -lm
else ifeq ($(PLATFORM),ipq6010)
	$(BAREMETAL_GCC) -nostartfiles -specs=nosys.specs -Wl,--gc-sections,--build-id=none,--no-warn-rwx-segments \
	    $(IPQ6010_LAYOUT) -Wl,-T,$(IPQ6010_LD) \
	    -o $@ $(BAREMETAL_OBJS) $(D_OUTPUT) $(VENDOR_OBJS) -lm
else ifeq ($(PLATFORM),mt7621)
	@# RouterBOOT loads an ELF, over TFTP or as the `kernel` file in flash.
	$(BAREMETAL_GCC:-gcc=-strip) -o $(TARGETDIR)/kernel $(TARGET)
endif
ifneq ($(filter esp%,$(PLATFORM)),)
	@echo ""
	@echo "=== D object ready: $(TARGET) ==="
	@echo "To build flashable firmware:  make esp-idf-build PLATFORM=$(PLATFORM)$(if $(BOARD), BOARD=$(BOARD)) CONFIG=$(CONFIG)"
	@echo "To flash:                     make esp-flash PLATFORM=$(PLATFORM)$(if $(BOARD), BOARD=$(BOARD))"
else ifeq ($(filter bl808 bk7231n bk7238 ipq4018 ipq6010 rtl8720 bk7258 bk7239n,$(PLATFORM)),)
	-@$(BINSTATS) $(TARGET) $(if $(BINSTATS_IMAGE),--image $(TARGETDIR)/$(BINSTATS_IMAGE)) $(BINSTATS_LEDGER)
endif
	@tmp=$$(mktemp "$(BUILD_STAMP).XXXXXX") && printf 'STAMPED_FLAGS := |%s|\nSTAMPED_SOURCES := %s\n' "$$OW_STAMP_FLAGS" "$$OW_STAMP_SOURCES" > "$$tmp" && $(call publish_tmp,$(BUILD_STAMP))

# =======================================================================
# Platform packaging: RouterOS container
# =======================================================================

.PHONY: routeros-container routeros-tar routeros-clean

ROUTEROS_TAR = $(TARGETDIR)/openwatt.tar

$(ROUTEROS_TAR): $(TARGET)
	@$(MAKE) --no-print-directory routeros-container
	@$(MAKE) --no-print-directory routeros-tar

ifneq ($(filter routeros-%,$(MAKECMDGOALS)),)
    CONTAINER_ENGINE := $(shell command -v podman 2>/dev/null || command -v docker 2>/dev/null || echo "")
endif

routeros-container:
ifeq ($(CONTAINER_ENGINE),)
	@echo "Error: Neither podman nor docker found. Please install one to build containers."
	@exit 1
else
	@echo "Building RouterOS container image with $(CONTAINER_ENGINE)..."
	@PODMAN_IGNORE_CGROUPSV1_WARNING=1 $(CONTAINER_ENGINE) build --platform=linux/arm64 \
		--build-arg BUILDNAME=$(BUILDNAME) \
		--build-arg CONFIG=$(CONFIG) \
		-f Dockerfile.mikrotik \
		-t openwatt:latest \
		-t openwatt:routeros .
	@echo ""
	@echo "Container image built successfully!"
	@echo "  Image: openwatt:routeros"
	@echo ""
	@echo "To export for MikroTik deployment:"
	@echo "  make PLATFORM=routeros CONFIG=$(CONFIG) routeros-tar"
	@echo ""
endif

routeros-tar:
ifeq ($(CONTAINER_ENGINE),)
	@echo "Error: Neither podman nor docker found."
	@exit 1
else
	@echo "Exporting container to $(ROUTEROS_TAR)..."
	@mkdir -p $(TARGETDIR) && stage=$$(mktemp -d "$(ROUTEROS_TAR).XXXXXX") || exit 1; $(CONTAINER_ENGINE) save openwatt:routeros -o "$$stage/openwatt.tar" && mv -f "$$stage/openwatt.tar" $(ROUTEROS_TAR); s=$$?; rm -rf "$$stage"; exit $$s
	@echo ""
	@echo "=== Build complete! ==="
	@echo "Container: $(ROUTEROS_TAR) ($$(du -h $(ROUTEROS_TAR) | cut -f1))"
	@echo ""
	@echo "Upload to router:"
	@echo "  scp $(ROUTEROS_TAR) admin@192.168.88.1:/openwatt.tar"
	@echo ""
	@echo "Or use deployment script:"
	@echo "  ./deploy-mikrotik.sh 192.168.88.1 admin"
	@echo ""
endif

routeros-clean:
ifeq ($(CONTAINER_ENGINE),)
	@echo "Skipping container cleanup (no container engine found)"
else
	@echo "Removing RouterOS container images..."
	-@$(CONTAINER_ENGINE) rmi openwatt:latest openwatt:routeros 2>/dev/null || true
	@rm -f openwatt.tar
endif

# =======================================================================
# Platform packaging: ESP-IDF firmware
# =======================================================================

.PHONY: esp-idf-build esp-flash esp-monitor esp-check-isr

ESP_IDF_PATH ?= $(or $(wildcard $(HOME)/.espressif/$(file <platforms/esp32-common/idf-revision)/esp-idf),$(lastword $(sort $(wildcard $(HOME)/.espressif/*/esp-idf))),$(lastword $(sort $(wildcard $(HOME)/esp/esp-idf*))))
ifeq ($(PLATFORM),esp32)
    ESP_PROJECT_DIR := platforms/esp32
    ESP_IDF_TARGET  := esp32
    ESP_REFERENCE_BOARD := ESP32-DevKitC V4 (ESP32-WROOM-32E)
    ESP_FLASH_SIZE := 4MB
    ESP_PSRAM_SIZE := 0MB
else ifeq ($(PLATFORM),esp32-s2)
    ESP_PROJECT_DIR := platforms/esp32s2
    ESP_IDF_TARGET  := esp32s2
    ESP_REFERENCE_BOARD := ESP32-S2-DevKitC-1-N8R2
    ESP_FLASH_SIZE := 8MB
    ESP_PSRAM_SIZE := 2MB
else ifeq ($(PLATFORM),esp32-s3)
    ESP_PROJECT_DIR := platforms/esp32s3
    ESP_IDF_TARGET  := esp32s3
    ESP_REFERENCE_BOARD := ESP32-S3-DevKitC-1-N16R8
    ESP_FLASH_SIZE := 16MB
    ESP_PSRAM_SIZE := 8MB
else ifeq ($(PLATFORM),esp32-s31)
    ESP_PROJECT_DIR := platforms/esp32s31
    ESP_IDF_TARGET  := esp32s31
    ESP_REFERENCE_BOARD := Generic ESP32-S31 (16 MB flash)
    ESP_FLASH_SIZE := 16MB
    ESP_PSRAM_SIZE := 0MB
else ifeq ($(PLATFORM),esp32-c2)
    ESP_PROJECT_DIR := platforms/esp32c2
    ESP_IDF_TARGET  := esp32c2
    ESP_REFERENCE_BOARD := ESP8684-DevKitC-02 (4 MB variant)
    ESP_FLASH_SIZE := 4MB
    ESP_PSRAM_SIZE := 0MB
else ifeq ($(PLATFORM),esp32-c3)
    ESP_PROJECT_DIR := platforms/esp32c3
    ESP_IDF_TARGET  := esp32c3
    ESP_REFERENCE_BOARD := ESP32-C3-DevKitM-1
    ESP_FLASH_SIZE := 4MB
    ESP_PSRAM_SIZE := 0MB
else ifeq ($(PLATFORM),esp32-c5)
    ESP_PROJECT_DIR := platforms/esp32c5
    ESP_IDF_TARGET  := esp32c5
    ESP_REFERENCE_BOARD := ESP32-C5-DevKitC-1 (N8R8 module)
    ESP_FLASH_SIZE := 8MB
    ESP_PSRAM_SIZE := 8MB
else ifeq ($(PLATFORM),esp32-c6)
    ESP_PROJECT_DIR := platforms/esp32c6
    ESP_IDF_TARGET  := esp32c6
    ESP_REFERENCE_BOARD := ESP32-C6-DevKitC-1 (N16 module)
    ESP_FLASH_SIZE := 16MB
    ESP_PSRAM_SIZE := 0MB
else ifeq ($(PLATFORM),esp32-h2)
    ESP_PROJECT_DIR := platforms/esp32h2
    ESP_IDF_TARGET  := esp32h2
    ESP_REFERENCE_BOARD := ESP32-H2-DevKitM-1-N4
    ESP_FLASH_SIZE := 4MB
    ESP_PSRAM_SIZE := 0MB
else ifeq ($(PLATFORM),esp32-p4)
    ESP_PROJECT_DIR := platforms/esp32p4
    ESP_IDF_TARGET  := esp32p4
    ESP_REFERENCE_BOARD := WT0132P4-A1 module
    ESP_FLASH_SIZE := 16MB
    ESP_PSRAM_SIZE := 32MB
else ifeq ($(PLATFORM),esp32-p4x)
    ESP_PROJECT_DIR := platforms/esp32p4x
    ESP_IDF_TARGET  := esp32p4
    ESP_REFERENCE_BOARD := ESP32-P4X-Function-EV-Board
    ESP_FLASH_SIZE := 16MB
    ESP_PSRAM_SIZE := 32MB
endif

ifdef ESP_PROJECT_DIR
    # The D object builds without IDF; these guard the firmware link.
    ifneq ($(filter esp-idf-build esp-flash,$(MAKECMDGOALS)),)
        # esp_hal_uart, which the main component requires, arrived with IDF 6.
        ifeq ($(wildcard $(ESP_IDF_PATH)/components/esp_hal_uart),)
            $(error No ESP-IDF v6 or newer at '$(ESP_IDF_PATH)'; set ESP_IDF_PATH)
        endif
        ifeq ($(XTENSA_TWO_STAGE),1)
            ifeq ($(ESPRESSIF_LLC),)
                $(error Xtensa firmware needs esp-clang's llc; install it with idf_tools.py install esp-clang)
            endif
            # llc cannot read bitcode from a newer LLVM major than its own.
            LLVM_MISMATCH := $(shell ldc=$$("$(DC)" --version | sed -n 's/.*LLVM \([0-9]*\)\..*/\1/p' | head -1); \
                llc=$$("$(ESPRESSIF_LLC)" --version | sed -n 's/.*LLVM version \([0-9]*\)\..*/\1/p' | head -1); \
                [ "$$ldc" -gt "$$llc" ] 2>/dev/null && echo "$(DC) is LLVM $$ldc but esp-clang's llc is LLVM $$llc")
            ifneq ($(LLVM_MISMATCH),)
                $(error $(LLVM_MISMATCH); pass an older LDC as DC=)
            endif
        endif
    endif
    esp_config_has_line = $(shell tr -d '\r' < "$(1)" | grep -Fxc '$(2)')
    ESP_BUILD_DIR := $(abspath $(OBJDIR)/esp-idf)
    ESP_SDKCONFIG := $(ESP_BUILD_DIR)/sdkconfig
    ESP_SDKCONFIG_DEFAULTS := $(abspath $(ESP_PROJECT_DIR)/sdkconfig.defaults);$(abspath platforms/esp32-common/sdkconfig.family.defaults)
    ifeq ($(CONFIG),unittest)
        ESP_UNITTEST_SDKCONFIG := $(wildcard $(ESP_PROJECT_DIR)/sdkconfig.unittest.defaults)
        ifneq ($(ESP_UNITTEST_SDKCONFIG),)
            ESP_SDKCONFIG_DEFAULTS := $(ESP_SDKCONFIG_DEFAULTS);$(abspath $(ESP_UNITTEST_SDKCONFIG))
        endif
    endif
    ifeq ($(NOEXCEPTIONS),1)
        ESP_NOEH_SDKCONFIG := platforms/esp32-common/sdkconfig.noexceptions.defaults
        ESP_SDKCONFIG_DEFAULTS := $(ESP_SDKCONFIG_DEFAULTS);$(abspath $(ESP_NOEH_SDKCONFIG))
    endif
    ifdef BOARD_CONFIG_DIR
        ESP_BOARD_SDKCONFIG := $(wildcard $(BOARD_CONFIG_DIR)/sdkconfig.defaults)
        ifeq ($(ESP_BOARD_SDKCONFIG),)
            $(error Espressif BOARD='$(BOARD)' is missing $(BOARD_CONFIG_DIR)/sdkconfig.defaults)
        endif
        ifneq ($(URT_BUILDING),)
            ifeq ($(call esp_config_has_line,$(ESP_BOARD_SDKCONFIG),CONFIG_ESPTOOLPY_FLASHSIZE_$(BOARD_FLASH_SIZE)=y),0)
                $(error BOARD_FLASH_SIZE=$(BOARD_FLASH_SIZE) disagrees with $(ESP_BOARD_SDKCONFIG))
            endif
            ifeq ($(call esp_config_has_line,$(ESP_BOARD_SDKCONFIG),CONFIG_SPIRAM=$(if $(filter 0MB,$(BOARD_PSRAM_SIZE)),n,y)),0)
                $(error BOARD_PSRAM_SIZE=$(BOARD_PSRAM_SIZE) requires CONFIG_SPIRAM=$(if $(filter 0MB,$(BOARD_PSRAM_SIZE)),n,y) in $(ESP_BOARD_SDKCONFIG))
            endif
        endif
        ESP_SDKCONFIG_DEFAULTS := $(ESP_SDKCONFIG_DEFAULTS);$(abspath $(ESP_BOARD_SDKCONFIG))
        ESP_REFERENCE_BOARD := $(BOARD)
        ESP_FLASH_SIZE := $(BOARD_FLASH_SIZE)
        ESP_PSRAM_SIZE := $(BOARD_PSRAM_SIZE)
    endif
    ifeq ($(COREDUMP),1)
        ESP_COREDUMP_SDKCONFIG := $(abspath $(ESP_PROJECT_DIR)/sdkconfig.coredump.defaults)
        ifeq ($(wildcard $(ESP_COREDUMP_SDKCONFIG)),)
            $(error Missing ESP-IDF coredump policy $(ESP_COREDUMP_SDKCONFIG))
        endif
        ESP_SDKCONFIG_DEFAULTS := $(ESP_SDKCONFIG_DEFAULTS);$(ESP_COREDUMP_SDKCONFIG)
    endif
    ifeq ($(filter wifi_ap,$(MOD_SET)),)
        ESP_SDKCONFIG_DEFAULTS := $(ESP_SDKCONFIG_DEFAULTS);$(abspath platforms/esp32-common/sdkconfig.no-softap.defaults)
    endif

    IDF_LOG_LEVEL ?= none
    ifeq ($(filter $(IDF_LOG_LEVEL),none error warn),)
        $(error Unknown IDF_LOG_LEVEL='$(IDF_LOG_LEVEL)'; valid: none | error | warn)
    endif
    ESP_IDF_LOG_SDKCONFIG := $(abspath platforms/esp32-common/sdkconfig.idf-log-$(IDF_LOG_LEVEL).defaults)
    ifeq ($(wildcard $(ESP_IDF_LOG_SDKCONFIG)),)
        $(error Missing ESP-IDF log policy $(ESP_IDF_LOG_SDKCONFIG))
    endif
    ESP_SDKCONFIG_DEFAULTS := $(ESP_SDKCONFIG_DEFAULTS);$(ESP_IDF_LOG_SDKCONFIG)
    ifneq ($(filter esp32-c5 esp32-c6 esp32-p4,$(PLATFORM)),)
        ESP_SDKCONFIG_DEFAULTS := $(ESP_SDKCONFIG_DEFAULTS);$(abspath platforms/esp32-common/sdkconfig.lld.defaults)
    endif
    ifneq ($(filter ble,$(MOD_SET)),)
        ESP_SDKCONFIG_DEFAULTS := $(ESP_SDKCONFIG_DEFAULTS);$(abspath platforms/esp32-common/sdkconfig.ble.defaults)
    endif
    ifeq ($(IDF_LOG_LEVEL),none)
        DFLAGS := $(DFLAGS) $(VERSION_FLAG)NoIDFLog
        ESP_IDF_LOG_ENABLED := 0
    else
        ESP_IDF_LOG_ENABLED := 1
    endif
endif

ifneq ($(ESP_IDF_TARGET)$(XTENSA_TWO_STAGE),)
ifeq ($(CONFIG),release)
    # Espressif's GNU linkers cannot fold identical functions.
    DFLAGS += --enable-merge-functions
endif
endif

ifeq ($(XTENSA_TWO_STAGE),1)
ESP_LINK_OBJ := $(TARGET).o
# IDF backtraces on Xtensa use the window-ABI walker, so the DWARF tables have no
# reader once exceptions are off; llc emits them for the whole app if asked.
ifeq ($(NOEXCEPTIONS),1)
    XTENSA_EH_FLAGS := --exception-model=default
else
    XTENSA_EH_FLAGS := --emit-dwarf-unwind=always --exception-model=dwarf
endif
$(ESP_LINK_OBJ): $(TARGET)
	"$(ESPRESSIF_LLC)" -O2 -mtriple=xtensa-none-elf --emulated-tls --mtext-section-literals --function-sections --data-sections $(XTENSA_EH_FLAGS) $(XTENSA_MATTR) $(XTENSA_LLC_EXTRA_FLAGS) --filetype=obj $< -o $@
else
ESP_LINK_OBJ := $(TARGET)
endif

.PHONY: esp-idf-build
esp-idf-build: $(ESP_LINK_OBJ)
ifndef ESP_PROJECT_DIR
	@echo "Error: No ESP-IDF project directory for PLATFORM=$(PLATFORM)"
	@exit 1
endif
	@echo "Building ESP-IDF firmware ($(ESP_IDF_TARGET))..."
	@echo "Hardware: $(ESP_REFERENCE_BOARD), flash $(ESP_FLASH_SIZE), PSRAM $(ESP_PSRAM_SIZE)"
# IDF expects .ctors on Xtensa and .init_array on RISC-V.
ifeq ($(ARCH),xtensa)
	@if "$(ESP_OBJDUMP)" -h "$(ESP_LINK_OBJ)" | grep -q "\.init_array"; then 		"$(ESP_OBJCOPY)" --rename-section .init_array=.ctors "$(ESP_LINK_OBJ)"; 	fi
endif
	@mkdir -p "$(ESP_BUILD_DIR)"; if [ "$$(cat "$(ESP_SDKCONFIG).defaults" 2>/dev/null)" != "$(ESP_SDKCONFIG_DEFAULTS)" ]; then rm -f "$(ESP_SDKCONFIG)"; echo "$(ESP_SDKCONFIG_DEFAULTS)" > "$(ESP_SDKCONFIG).defaults"; fi
	bash -c '. "$(ESP_IDF_PATH)/export.sh" > /dev/null 2>&1 && \
		cd "$(ESP_PROJECT_DIR)" && \
		idf.py -B "$(ESP_BUILD_DIR)" -DIDF_TARGET=$(ESP_IDF_TARGET) \
			-DSDKCONFIG="$(ESP_SDKCONFIG)" -DSDKCONFIG_DEFAULTS="$(ESP_SDKCONFIG_DEFAULTS)" \
			-DOPENWATT_OBJ=$(abspath $(ESP_LINK_OBJ)) \
			-DIDF_LOG_ENABLED=$(ESP_IDF_LOG_ENABLED) \
			-DOPENWATT_COREDUMP=$(COREDUMP) \
			-DPRESERVE_NVS=$(if $(filter 1,$(PRESERVE_NVS)),1,0) \
			-DUSE_LWIP=$(if $(filter 1,$(USE_INTERNAL_IP_STACK)),0,1) \
			-DOW_FATFS=$(if $(filter fs_fatfs,$(MOD_SET)),1,0) \
			-DUSE_ETHERNET=$(USE_ETHERNET) -DOW_FS_BACKEND=$(or $(patsubst fs_%,%,$(filter fs_littlefs fs_spiffs,$(MOD_SET))),none) build'
	cp "$(ESP_BUILD_DIR)/openwatt.bin" "$(TARGETDIR)/openwatt.bin"
	$(if $(BOARD_OTA_FILENAME),cp "$(ESP_BUILD_DIR)/openwatt.bin" "$(TARGETDIR)/$(BOARD_OTA_FILENAME)")
	cp "$(ESP_BUILD_DIR)/bootloader/bootloader.bin" "$(TARGETDIR)/bootloader.bin"
	cp "$(ESP_BUILD_DIR)/partition_table/partition-table.bin" "$(TARGETDIR)/partition-table.bin"
	cp -f "$(ESP_BUILD_DIR)/ota_data_initial.bin" "$(TARGETDIR)/ota_data_initial.bin" 2>/dev/null || true
	-@$(BINSTATS) "$(ESP_BUILD_DIR)/openwatt.elf" --image "$(TARGETDIR)/openwatt.bin" --partition-table "$(TARGETDIR)/partition-table.bin" $(BINSTATS_LEDGER)
	@echo ""
	@echo "=== Firmware ready: $(TARGETDIR)/ ==="
	@echo "  openwatt.bin"
	$(if $(BOARD_OTA_FILENAME),@echo "  $(BOARD_OTA_FILENAME)       app-only OTA image")
	@echo "  bootloader.bin"
	@echo "  partition-table.bin"
	@echo ""
	@echo "Flash with:"
	@echo "  make esp-flash PLATFORM=$(PLATFORM)$(if $(BOARD), BOARD=$(BOARD)) ESPPORT=<port>"

# @critical code must not call into flash-mapped sections; the call would fault
# whenever it runs with the instruction cache disabled.
ESP_OBJDUMP := $(if $(filter xtensa,$(ARCH)),$(ESPRESSIF_XTENSA_BIN)/xtensa-esp-elf-objdump,$(ESPRESSIF_RISCV32_BIN)/riscv32-esp-elf-objdump)
ESP_OBJCOPY := $(if $(filter xtensa,$(ARCH)),$(ESPRESSIF_XTENSA_BIN)/xtensa-esp-elf-objcopy,$(ESPRESSIF_RISCV32_BIN)/riscv32-esp-elf-objcopy)

esp-check-isr:
	@python3 test/check_isr_safety.py "$(ESP_BUILD_DIR)/openwatt.elf" --objdump "$(ESP_OBJDUMP)"

esp-flash: esp-idf-build
	. "$(ESP_IDF_PATH)/export.sh" > /dev/null 2>&1 && \
		cd "$(ESP_PROJECT_DIR)" && \
		idf.py -B "$(ESP_BUILD_DIR)" flash

esp-monitor:
	. "$(ESP_IDF_PATH)/export.sh" > /dev/null 2>&1 && \
		cd "$(ESP_PROJECT_DIR)" && \
		idf.py -B "$(ESP_BUILD_DIR)" monitor

# =======================================================================
# Clean
# =======================================================================

clean:
	rm -rf $(OBJDIR) $(TARGETDIR)
ifeq ($(ROUTEROS_BUILD),1)
	@$(MAKE) --no-print-directory routeros-clean
endif

BUILD_FLAGS := $(DFLAGS) $(RAM_IMAGE) $(RAM_IMAGE_PACKER)$(if $(IPQ6010_LAYOUT), $(IPQ6010_LAYOUT))

# What the last successful build compiled; the bars keep the flags' whitespace exact.
HASH_SIGN := \#
-include $(BUILD_STAMP)
$(BUILD_STAMP): ;
STAMP_WAS := $(STAMPED_FLAGS)$(strip $(STAMPED_SOURCES))
STAMP_NOW := |$(BUILD_FLAGS)|$(strip $(SOURCES))
ifneq ($(STAMP_WAS),$(STAMP_NOW))
.PHONY: FORCE
FORCE:
$(TARGET): FORCE
endif

.PHONY: release unittest
release unittest:
	@echo "$@ build started"
	@$(MAKE) --no-print-directory CONFIG=$@ build
	@echo "$@ build finished"

ifeq ($(PLATFORM),rp2040)
include $(URT_DIR)/platforms/rp2/boot2.mk
endif
