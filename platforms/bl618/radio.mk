# Bouffalo SDK e6e8da79a50aeb4fcb67ac380c3bd8885cd56faf (Sipeed M0P).
.DEFAULT_GOAL := build
BL618_SDK ?= ../bouffalo-sdk
ifneq ($(URT_BUILDING),)
  ifeq ($(wildcard $(BL618_SDK)/drivers/rfparam),)
    $(error No Bouffalo SDK at BL618_SDK=$(BL618_SDK). platforms/bl618/README.md shows how to fetch it)
  endif
endif
bl_radio := platforms/bl618/radio
bl_vendor := third_party/urt/platforms/bl618/vendor/wifi
bl_std := $(BL618_SDK)/drivers/soc/bl616/std
bl_hal := $(BL618_SDK)/drivers/lhal
bl_rf := $(BL618_SDK)/drivers/rfparam
bl_obj := $(OBJDIR)/radio
bl_sources := $(bl_vendor)/supplicant.c $(bl_rf)/Src/rfparam_adapter.c $(bl_rf)/Src/rfparam_rftlv.c \
    $(addprefix $(bl_std)/src/bl616_,aon.c mfg_media.c mfg_efuse.c mfg_flash.c ef_cfg.c) \
    $(bl_hal)/src/bflb_ef_ctrl.c $(bl_radio)/platform.c $(bl_radio)/xtal-clock.c $(bl_radio)/ctype-table.c
bl_objects := $(addprefix $(bl_obj)/,$(notdir $(bl_sources:.c=.o)))
bl_includes := $(bl_radio) $(bl_vendor)/include $(BL618_SDK) $(bl_std)/include $(bl_std)/include/hardware \
    $(bl_hal)/include $(bl_hal)/src/flash $(bl_hal)/include/arch $(bl_hal)/include/arch/risc-v/t-head/Core/Include \
    $(bl_hal)/include/arch/risc-v/t-head $(bl_rf)/Inc $(BL618_SDK)/components/utils/log
bl_flags = -march=rv32imafc -mabi=ilp32f $(BAREMETAL_SPECS) -ffreestanding -Os -fshort-enums \
    -ffunction-sections -fdata-sections -DPLATFORM_PRIVDE_ERRNO \
    -DBL616 -DARCH_RISCV -DBFLB_USE_HAL_DRIVER -DRFPARAM_BL616 \
    -DEF_CTRL_EF_IF_0_BUSY_MASK=EF_CTRL_EF_IF_0_BUSY_MSK -DEF_CTRL_EF_IF_0_AUTOLOAD_DONE_MASK=EF_CTRL_EF_IF_0_AUTOLOAD_DONE_MSK
BL618_RADIO_FRAME_OBJ := $(bl_obj)/frame_io.o
BL618_RADIO_LIBS := $(bl_vendor)/lib/libwifi6.a $(bl_vendor)/lib/librf.a $(bl_obj)/radio.a
BL618_RADIO_FLAGS := -L--wrap=net_l2_socket_create -L--wrap=net_l2_socket_delete -L--wrap=net_quick_dhcp_restore -L--wrap=net_quick_dhcp_stop -L--wrap=rfparam_init -L--wrap=udelay -L--wrap=chan_tbtt_start -L--wrap=fhost_tx_start -L--wrap=rxu_cntrl_frame_handle -L--wrap=fhost_cntrl_cfgrwnx_cmd_send -L--wrap=fhost_rx_set_mgmt_cb -L--wrap=tx_desc_init_for_fhost -L--defsym=close=_close -L--defsym=read=_read -L--defsym=write=_write -L--defsym=lseek=_lseek
vpath %.c $(sort $(dir $(bl_sources))) $(bl_vendor)
bl_compile = $(BAREMETAL_GCC) $(bl_flags) $(addprefix -I,$(bl_includes)) -MMD -MP -c $< -o $@
$(bl_obj)/%.o: %.c platforms/bl618/radio.mk
	@mkdir -p $(@D)
	$(bl_compile)

# The SDK assigns int32_t rfparam_load to an int8_t callback. Adapt its
# return type in the build directory, leaving the SDK checkout untouched.
$(bl_obj)/rfparam_adapter.c: $(bl_rf)/Src/rfparam_adapter.c platforms/bl618/radio.mk
	@mkdir -p $(@D)
	sed -e '/^int32_t rfparam_init(/i static int8_t bl618_load_callback(struct wl_param_t *p) { return (int8_t)rfparam_load(p); }' \
	    -e 's/param_load = rfparam_load;/param_load = bl618_load_callback;/' $< > $@
$(bl_obj)/rfparam_adapter.o: $(bl_obj)/rfparam_adapter.c
	$(bl_compile)

-include $(bl_objects:.o=.d) $(BL618_RADIO_FRAME_OBJ:.o=.d)
$(bl_obj)/radio.a: $(bl_objects)
	riscv64-unknown-elf-ar rcs $@ $^
ifneq ($(filter ble,$(MOD_SET)),)
  DFLAGS += $(VERSION_FLAG)BL618Ble
  BL618_RADIO_LIBS += $(BL618_SDK)/components/wireless/bluetooth/btblecontroller/lib/libbtblecontroller_bl616_ble1m10s1bredr0.a
endif
ifneq ($(filter wpan,$(MOD_SET)),)
  DFLAGS += $(VERSION_FLAG)BL618Wpan -L--defsym=arch_memcpy=memcpy
  BL618_RADIO_LIBS += $(bl_obj)/liblmac154.a
  BL618_RADIO_FLAGS += -L--wrap=mm_hw_idle_evt
endif
$(bl_obj)/liblmac154.a: third_party/urt/platforms/bl618/vendor/wpan/lib/liblmac154.a
	@mkdir -p $(@D)
	riscv64-unknown-elf-objcopy --globalize-symbol=lmac154_recvInfo $< $@
$(TARGET): $(BL618_RADIO_LIBS)
