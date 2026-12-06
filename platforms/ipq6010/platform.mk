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
ARM_TIMER := $(URT_SRCDIR)/urt/driver/arm64/timer.d
URT_IRQ := $(URT_SRCDIR)/urt/driver/irq.d
IPQ_IRQ := $(URT_SRCDIR)/urt/driver/ipq6010/irq.d
IPQ_RESET := $(URT_SRCDIR)/urt/driver/ipq6010/reset.d
PROBE_IMPORTS := $(IPQ_DIR)/platform.mk $(ARM_TIMER) $(URT_IRQ) $(IPQ_IRQ)
PROBE_MODULES := $(OBJDIR)/uart.o $(OBJDIR)/timer.o $(OBJDIR)/irq.o $(OBJDIR)/gic.o $(OBJDIR)/reset.o
PROBE_OBJECTS := $(OBJDIR)/start.o $(PROBE_MODULES)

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

define compile_probe
	cd $(IPQ_DIR) && $(LDC) -c -betterC -release $(if $(filter release,$(CONFIG)),-O2,-g) \
		-mtriple=aarch64-none-elf -mcpu=cortex-a53 -mattr=-fp-armv8,-neon,+strict-align \
		-relocation-model=static -d-version=IPQ6010 \
		-mv="urt.driver.arm64.timer=$(abspath $(ARM_TIMER))" \
		-mv="urt.driver.irq=$(abspath $(URT_IRQ))" \
		-mv="urt.driver.ipq6010.irq=$(abspath $(IPQ_IRQ))" \
		-of="$(abspath $@)" "$(abspath $<)"
endef

$(OBJDIR)/uart.o: $(BOARD_CONFIG_DIR)/uart.d $(PROBE_IMPORTS) | $(OBJDIR)
	$(compile_probe)

$(OBJDIR)/timer.o: $(ARM_TIMER) $(PROBE_IMPORTS) | $(OBJDIR)
	$(compile_probe)

$(OBJDIR)/irq.o: $(URT_IRQ) $(PROBE_IMPORTS) | $(OBJDIR)
	$(compile_probe)

$(OBJDIR)/gic.o: $(IPQ_IRQ) $(PROBE_IMPORTS) | $(OBJDIR)
	$(compile_probe)

$(OBJDIR)/reset.o: $(IPQ_RESET) $(PROBE_IMPORTS) | $(OBJDIR)
	$(compile_probe)

$(TARGETDIR)/kernel: $(PROBE_OBJECTS) $(IPQ_DIR)/routerboot.ld $(BOARD_MAKEFILES) | $(TARGETDIR)
	$(CROSS_COMPILE)ld --build-id=none --gc-sections --no-warn-rwx-segments -s \
		--defsym=routerboot_load_address=$(ROUTERBOOT_LOAD_ADDRESS) \
		-T $(IPQ_DIR)/routerboot.ld -o $@ $(PROBE_OBJECTS)

clean:
	rm -rf $(OBJDIR) $(TARGETDIR)
