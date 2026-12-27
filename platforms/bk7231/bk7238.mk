# Sparkleiot/matter_bk7238_lighting_sdk 9716c8b5f18c2cc9f3730bf34eaf5fdc864d0d97
# BK7238_SDK points at beken378 with LFS archives materialised under lib.
.DEFAULT_GOAL := build
BK38_DIR := $(URT_SRCDIR)/urt/driver/bk7231
BK38_OUT := $(OBJDIR)/radio
BK38_LIBS := $(addprefix $(BK7238_SDK)/lib/,librwnx_bk7238.a libcal_bk7238.a librf_use_bk7238.a libsupplicant.a)
BK38_VENDOR := driver/common/dd.c driver/common/drv_model.c driver/dma/dma.c driver/phy/phy_trident.c \
    driver/rw_pub/rw_platf_pub.c driver/saradc/saradc_bk7238.c driver/sys_ctrl/sys_ctrl.c \
    func/rwnx_intf/rw_ieee80211.c func/rwnx_intf/rw_msdu.c func/rwnx_intf/rw_msg_rx.c \
    func/rwnx_intf/rw_msg_tx.c func/rwnx_intf/rw_tx_buffering.c func/bk7011_cal/bk_cal_pub.c \
    func/power_save/low_voltage_compensation.c func/power_save/low_voltage_ps.c \
    func/power_save/power_save.c func/temp_detect/temp_detect.c app/config/param_config.c \
    func/wlan_ui/wlan_ui.c os/mem_arch.c os/str_arch.c func/power_save/mcu_ps.c \
    func/ble_wifi_exchange/ble_wifi_port.c func/misc/target_util.c driver/calendar/calendar.c \
    driver/icu/icu.c driver/gpio/gpio.c driver/macphy_bypass/mac_phy_bypass.c \
    driver/ble/ble_5_2/platform/7238/entry/ble_main.c \
    driver/ble/ble_5_2/platform/7238/driver/rf/ble_rf_port.c
ifeq ($(BK7238_BLE),1)
    ifeq ($(strip $(BK7238_BLE_SDK)),)
        $(error Set BK7238_BLE_SDK to the pinned controller archive directory)
    endif
    # The controller and platform must agree on exchange memory size.
    # 2019LuckyLiu/bk7238_quectel_sdk d266bb9ab06b5d5f9160d84bb6059dc20e465a65, ql_kernel/prebuilds
    BK38_VENDOR := $(filter-out %/ble_main.c %/ble_rf_port.c,$(BK38_VENDOR))
    BK38_LIBS += $(addprefix $(BK7238_BLE_SDK)/,libble.a libble_pub.a)
    DFLAGS += -d-version=BK7238Ble -L--wrap=rwip_eif_get -L--wrap=ble_send_msg -L--wrap=platform_reset -L--wrap=os_zalloc
endif
BK38_LOCAL := sdk_shim.c rw_shim.c rw_ap.c radio_flash.c bk7238/abi38.c
BK38_INC := common func/wpa_supplicant_2_9/src func/lwip_intf/lwip-2.0.2/src/include app app/config app/standalone-station app/standalone-ap ip/common ip/ke ip/mac \
    ip/lmac/src/hal ip/lmac/src/mm ip/lmac/src/ps ip/lmac/src/rd ip/lmac/src/rwnx ip/lmac/src/rx \
    ip/lmac/src/scan ip/lmac/src/sta ip/lmac/src/tx ip/lmac/src/vif ip/lmac/src/rx/rxl ip/lmac/src/tx/txl \
    ip/lmac/src/chan ip/umac/src/rc ip/umac/src/apm ip/umac/src/bam ip/umac/src/llc ip/umac/src/me \
    ip/umac/src/rxu ip/umac/src/scanu ip/umac/src/sm ip/umac/src/txu driver/include driver/common/reg \
    driver/common driver/entry driver/dma driver/phy driver/pwm driver/flash driver/rw_pub driver/sys_ctrl \
    driver/gpio driver/icu driver/i2c func/include func/bk7011_cal func/user_driver func/power_save \
    func/uart_debug func/rwnx_intf func/temp_detect func/lwip_intf/lwip-2.0.2/port \
    func/lwip_intf/lwip-2.0.2/src/include/lwip os/include release func/wpa_supplicant_2_9/src/utils \
    func/wpa_supplicant_2_9/src/common func/wpa_supplicant_2_9/wpa_supplicant \
    func/wpa_supplicant_2_9/src/drivers driver/ble/ble_5_2/platform/7238/entry func/wpa_supplicant_2_9/hostapd \
    func/ble_wifi_exchange func/wpa_supplicant_2_9/bk_patch app/http
BK38_RF_INC := driver/ble/ble_5_2/arch/armv5 driver/ble/ble_5_2/arch/armv5/ll \
    driver/ble/ble_5_2/ble_lib/ip/ble/hl/api driver/ble/ble_5_2/ble_lib/ip/ble/ll/api \
    driver/ble/ble_5_2/ble_lib/ip/ble/ll/import/reg driver/ble/ble_5_2/ble_lib/ip/em/api \
    driver/ble/ble_5_2/ble_lib/ip/sch/import driver/ble/ble_5_2/ble_lib/modules/common/api \
    driver/ble/ble_5_2/ble_lib/modules/ke/api driver/ble/ble_5_2/ble_lib/modules/rwip/api \
    driver/ble/ble_5_2/ble_lib/modules/rwip/src driver/ble/ble_5_2/ble_pub/app/api \
    driver/ble/ble_5_2/ble_pub/ui driver/ble/ble_5_2/platform/7238/config \
    driver/ble/ble_5_2/platform/7238/driver/reg driver/ble/ble_5_2/platform/7238/driver/rf \
    driver/ble/ble_5_2/platform/7238/driver/uart driver/ble/ble_5_2/platform/7238/entry driver/macphy_bypass \
    app

# Only the declaration ABI comes from rtos_pub.h. uRT supplies the task and queue operations.
BK38_FLAGS := -mcpu=arm968e-s -marm -mfloat-abi=soft -std=gnu99 -Os -g -ffunction-sections -fdata-sections \
    -fno-strict-aliasing -D_SYS_RTOS_H_ -DCFG_OS_FREERTOS=1 -DCFG_SUPPORT_ALIOS=0 -DCFG_SUPPORT_RTT=0 \
    -DFIX_REALLOC_ISSUE -I$(BK38_DIR)/bk7238 -include rtos_pub.h -include allocator.h \
    $(addprefix -I$(BK7238_SDK)/,$(BK38_INC))
BK38_OBJS := $(addprefix $(BK38_OUT)/,$(BK38_VENDOR:.c=.o)) $(addprefix $(BK38_OUT)/urt/,$(BK38_LOCAL:.c=.o))
# mcu_ps.c uses two wake-pin helpers without including the GPIO declarations.
$(BK38_OUT)/func/power_save/mcu_ps.o: BK38_FLAGS += -include gpio_pub.h
$(BK38_OUT)/driver/icu/icu.o: BK38_FLAGS += -Dicu_init=radio_icu_init
$(filter $(BK38_OUT)/driver/ble/% $(BK38_OUT)/driver/macphy_bypass/%,$(BK38_OBJS)): BK38_FLAGS += $(addprefix -I$(BK7238_SDK)/,$(BK38_RF_INC))

$(filter $(BK38_OUT)/urt/%,$(BK38_OBJS)): $(BK38_OUT)/urt/%.o: $(BK38_DIR)/%.c
$(filter-out $(BK38_OUT)/urt/%,$(BK38_OBJS)): $(BK38_OUT)/%.o: $(BK7238_SDK)/%.c
$(BK38_OBJS): platforms/bk7231/bk7238.mk
	@mkdir -p $(@D)
	arm-none-eabi-gcc $(BK38_FLAGS) -MMD -MP -c $(filter %.c,$^) -o $@

-include $(BK38_OBJS:.o=.d)
BK_BEKEN_LIB := $(BK38_OUT)/libbeken$(if $(filter 1,$(BK7238_BLE)),-ble).a
# Even cached builds must reject a controller with a different heap or IRQ ABI.
.PHONY: check-bk7238-sdk
check-bk7238-sdk:
	cd "$(BK7238_SDK)/lib" && sha256sum -c "$(abspath platforms/bk7231/bk7238-wifi.sha256)"
ifeq ($(BK7238_BLE),1)
	cd "$(BK7238_BLE_SDK)" && sha256sum -c "$(abspath platforms/bk7231/bk7238-ble.sha256)"
endif

$(BK38_OBJS) $(BK_BEKEN_LIB): | check-bk7238-sdk
$(BK_BEKEN_LIB): $(BK38_OBJS)
	arm-none-eabi-ar rcs $@ $^

DFLAGS += -L--start-group -L$(BK_BEKEN_LIB) $(addprefix -L,$(BK38_LIBS)) -L--end-group
