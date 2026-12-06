# RouterBOOT bring-up image. The uRT platform backend is not wired yet.
.DEFAULT_GOAL := build
CONFIG ?= release
ifeq ($(BOARD_CONFIG_DIR),)
    $(error PLATFORM=ipq6010 requires BOARD=hap-ax2)
endif
ifeq ($(filter $(CONFIG),debug release),)
    $(error IPQ6010 firmware supports CONFIG=debug or CONFIG=release)
endif

CROSS_COMPILE ?= aarch64-none-elf-
LDC ?= ldc2
PYTHON ?= python3
IPQ_DIR := platforms/ipq6010
OBJDIR := obj/ipq6010_$(BOARD)_$(CONFIG)
TARGETDIR := bin/ipq6010_$(BOARD)_$(CONFIG)
PROBE_OBJECTS := $(OBJDIR)/start.o $(OBJDIR)/uart.o

.PHONY: build release check clean
build: $(TARGETDIR)/kernel

release:
	$(MAKE) CONFIG=release build

check: build
	$(PYTHON) $(IPQ_DIR)/check-elf.py $(TARGETDIR)/kernel $(ROUTERBOOT_LOAD_ADDRESS)

$(OBJDIR) $(TARGETDIR):
	mkdir -p $@

$(OBJDIR)/start.o: $(IPQ_DIR)/start.S $(IPQ_DIR)/platform.mk | $(OBJDIR)
	$(CROSS_COMPILE)as -mcpu=cortex-a53 -o $@ $<

$(OBJDIR)/uart.o: $(BOARD_CONFIG_DIR)/uart.d $(IPQ_DIR)/platform.mk | $(OBJDIR)
	cd $(IPQ_DIR) && $(LDC) -c -betterC -release $(if $(filter release,$(CONFIG)),-O2,-g) \
		-mtriple=aarch64-none-elf -mcpu=cortex-a53 -mattr=-fp-armv8,-neon,+strict-align \
		-relocation-model=static -of="$(abspath $@)" "$(abspath $<)"

$(TARGETDIR)/kernel: $(PROBE_OBJECTS) $(IPQ_DIR)/routerboot.ld $(BOARD_MAKEFILES) | $(TARGETDIR)
	$(CROSS_COMPILE)ld --build-id=none --no-warn-rwx-segments -s \
		--defsym=routerboot_load_address=$(ROUTERBOOT_LOAD_ADDRESS) \
		-T $(IPQ_DIR)/routerboot.ld -o $@ $(PROBE_OBJECTS)

clean:
	rm -rf $(OBJDIR) $(TARGETDIR)
