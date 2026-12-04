BUILDDIR ?= build
OUTPUT   ?= $(BUILDDIR)/libameba_glue.a

AMEBA_SDK_ROOT ?= ../../../ambd_sdk
AMEBA_HP := $(AMEBA_SDK_ROOT)/project/realtek_amebaD_va0_example/GCC-RELEASE/project_hp

CC := arm-none-eabi-gcc
AR := arm-none-eabi-ar

CFLAGS := -mcpu=cortex-m33 -mthumb -mcmse -mfloat-abi=hard -mfpu=fpv5-sp-d16
CFLAGS += -Os -g -ffunction-sections -fdata-sections -std=gnu99
CFLAGS += -DCONFIG_PLATFORM_8721D -DARM_CORE_CM4
CFLAGS += -I$(AMEBA_SDK_ROOT)/component/common/api
CFLAGS += -I$(AMEBA_SDK_ROOT)/component/common/mbed/api
CFLAGS += -I$(AMEBA_SDK_ROOT)/component/common/mbed/hal
CFLAGS += -I$(AMEBA_SDK_ROOT)/component/common/mbed/targets/hal/rtl8721d
CFLAGS += -I$(AMEBA_SDK_ROOT)/component/os/freertos
CFLAGS += -I$(AMEBA_SDK_ROOT)/component/os/freertos/freertos_v10.2.0/Source/include
CFLAGS += -I$(AMEBA_SDK_ROOT)/component/os/freertos/freertos_v10.2.0/Source/portable/GCC/ARM_CM33/non_secure
CFLAGS += -I$(AMEBA_SDK_ROOT)/component/soc/realtek/amebad/cmsis
CFLAGS += -I$(AMEBA_SDK_ROOT)/component/soc/realtek/amebad/fwlib/include
CFLAGS += -I$(AMEBA_SDK_ROOT)/component/soc/realtek/amebad/app/monitor/include
CFLAGS += -I$(AMEBA_HP)/inc

SRCS := main.c
OBJS := $(SRCS:%.c=$(BUILDDIR)/%.o)

all: $(OUTPUT)

$(BUILDDIR)/%.o: %.c
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) -c $< -o $@

$(OUTPUT): $(OBJS)
	$(AR) rcs $@ $^

clean:
	rm -rf $(BUILDDIR)

.PHONY: all clean
