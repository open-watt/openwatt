# Sparkleiot/matter_bk7238_lighting_sdk 9716c8b5f18c2cc9f3730bf34eaf5fdc864d0d97
# BEKEN_SDK points at beken378 with LFS archives materialised under lib.
.DEFAULT_GOAL := build
ifeq ($(PLATFORM),bk7238)
    BEKEN_BLE := driver/ble/ble_5_2
    BEKEN_BLE_DIR := $(BEKEN_BLE)/platform/7238
    BEKEN_ADC := saradc_bk7238
    BEKEN_RF_INC := $(addprefix $(BEKEN_BLE)/ble_lib/,modules/rwip/api modules/rwip/src)
else
    BEKEN_BLE := driver/ble/ble_5_1
    BEKEN_BLE_DIR := $(BEKEN_BLE)/platform/7231n
    BEKEN_ADC := saradc
    BEKEN_RF_INC := $(BEKEN_BLE)/ble_lib/ip/ble/hl/inc $(BEKEN_BLE)/ble_pub/prf $(BEKEN_BLE_DIR)/rwip/api
endif
BEKEN_DIR := $(URT_SRCDIR)/urt/driver/bk7231
BEKEN_OUT := $(OBJDIR)/radio
BEKEN_LIBS := $(addprefix $(BEKEN_SDK)/lib/,librwnx_$(PLATFORM).a libcal_$(PLATFORM).a librf_use_$(PLATFORM).a libsupplicant.a)
BEKEN_VENDOR := driver/common/dd.c driver/common/drv_model.c driver/dma/dma.c driver/phy/phy_trident.c \
    driver/rw_pub/rw_platf_pub.c driver/saradc/$(BEKEN_ADC).c driver/sys_ctrl/sys_ctrl.c \
    func/rwnx_intf/rw_ieee80211.c func/rwnx_intf/rw_msdu.c func/rwnx_intf/rw_msg_rx.c \
    func/rwnx_intf/rw_msg_tx.c func/rwnx_intf/rw_tx_buffering.c func/bk7011_cal/bk_cal_pub.c \
    func/power_save/low_voltage_compensation.c func/power_save/low_voltage_ps.c \
    func/power_save/power_save.c func/temp_detect/temp_detect.c app/config/param_config.c \
    func/wlan_ui/wlan_ui.c os/mem_arch.c os/str_arch.c func/power_save/mcu_ps.c \
    func/ble_wifi_exchange/ble_wifi_port.c func/misc/target_util.c driver/calendar/calendar.c \
    driver/icu/icu.c driver/gpio/gpio.c driver/macphy_bypass/mac_phy_bypass.c \
    $(BEKEN_BLE_DIR)/entry/ble_main.c \
    $(BEKEN_BLE_DIR)/driver/rf/ble_rf_port.c
ifeq ($(BK7238_BLE),1)
    ifeq ($(strip $(BK7238_BLE_SDK)),)
        $(error Set BK7238_BLE_SDK to the pinned controller archive directory)
    endif
    # The controller and platform must agree on exchange memory size.
    # 2019LuckyLiu/bk7238_quectel_sdk d266bb9ab06b5d5f9160d84bb6059dc20e465a65, ql_kernel/prebuilds
    BEKEN_VENDOR := $(filter-out %/ble_main.c %/ble_rf_port.c,$(BEKEN_VENDOR))
    BEKEN_LIBS += $(addprefix $(BK7238_BLE_SDK)/,libble.a libble_pub.a)
endif
ifeq ($(BK7231N_BLE),1)
    BEKEN_VENDOR += $(addprefix $(BEKEN_BLE_DIR)/,rwip/src/rwip.c rwip/src/rwble.c driver/rf/rf_xvr.c)
    BEKEN_LIBS += $(BEKEN_SDK)/lib/libble_bk7231n.a
    BEKEN_RF_INC += $(addprefix $(BEKEN_BLE)/ble_lib/,ip/ble/ll/src ip/hci/api ip/sch/api modules/aes/api \
        modules/dbg/api modules/ecc_p256/api modules/h4tl/api) $(BEKEN_BLE_DIR)/rwip/import/reg
endif
BEKEN_BLE_ON := $(filter 1,$(BK7238_BLE) $(BK7231N_BLE))
ifneq ($(BEKEN_BLE_ON),)
    DFLAGS += -d-version=BekenBle -L--wrap=rwip_eif_get -L--wrap=ble_send_msg -L--wrap=platform_reset -L--wrap=os_zalloc
endif
BEKEN_LOCAL := sdk_shim.c rw_shim.c rw_ap.c radio_flash.c native/abi.c
BEKEN_INC := common func/wpa_supplicant_2_9/src func/lwip_intf/lwip-2.0.2/src/include app app/config app/standalone-station app/standalone-ap ip/common ip/ke ip/mac \
    ip/lmac/src/hal ip/lmac/src/mm ip/lmac/src/ps ip/lmac/src/rd ip/lmac/src/rwnx ip/lmac/src/rx \
    ip/lmac/src/scan ip/lmac/src/sta ip/lmac/src/tx ip/lmac/src/vif ip/lmac/src/rx/rxl ip/lmac/src/tx/txl \
    ip/lmac/src/chan ip/umac/src/rc ip/umac/src/apm ip/umac/src/bam ip/umac/src/llc ip/umac/src/me \
    ip/umac/src/rxu ip/umac/src/scanu ip/umac/src/sm ip/umac/src/txu driver/include driver/common/reg \
    driver/common driver/entry driver/dma driver/phy driver/pwm driver/flash driver/rw_pub driver/sys_ctrl \
    driver/gpio driver/icu driver/i2c func/include func/bk7011_cal func/user_driver func/power_save \
    func/uart_debug func/rwnx_intf func/temp_detect func/lwip_intf/lwip-2.0.2/port \
    func/lwip_intf/lwip-2.0.2/src/include/lwip os/include release func/wpa_supplicant_2_9/src/utils \
    func/wpa_supplicant_2_9/src/common func/wpa_supplicant_2_9/wpa_supplicant \
    func/wpa_supplicant_2_9/src/drivers $(BEKEN_BLE_DIR)/entry func/wpa_supplicant_2_9/hostapd \
    func/ble_wifi_exchange func/wpa_supplicant_2_9/bk_patch app/http
BEKEN_RF_INC += $(addprefix $(BEKEN_BLE)/,arch/armv5 arch/armv5/ll ble_lib/ip/ble/hl/api ble_lib/ip/ble/ll/api \
    ble_lib/ip/ble/ll/import/reg ble_lib/ip/em/api ble_lib/ip/sch/import ble_lib/modules/common/api \
    ble_lib/modules/ke/api ble_pub/app/api ble_pub/ui) \
    $(addprefix $(BEKEN_BLE_DIR)/,config driver/reg driver/rf driver/uart entry) driver/macphy_bypass app

# Only the declaration ABI comes from rtos_pub.h. uRT supplies the task and queue operations.
BEKEN_FLAGS := -mcpu=arm968e-s -marm -mfloat-abi=soft -std=gnu99 -Os -g -ffunction-sections -fdata-sections \
    -fno-strict-aliasing -D_SYS_RTOS_H_ -DCFG_OS_FREERTOS=1 -DCFG_SUPPORT_ALIOS=0 -DCFG_SUPPORT_RTT=0 \
    -DFIX_REALLOC_ISSUE -I$(BEKEN_DIR)/native -DBEKEN_NATIVE -DBEKEN_SYS_CONFIG='"sys_config_$(PLATFORM).h"' -include rtos_pub.h -include allocator.h \
    $(addprefix -I$(BEKEN_SDK)/,$(BEKEN_INC))
BEKEN_OBJS := $(addprefix $(BEKEN_OUT)/,$(BEKEN_VENDOR:.c=.o)) $(addprefix $(BEKEN_OUT)/urt/,$(BEKEN_LOCAL:.c=.o))
ifneq ($(BK_UF_ARCHIVE),)
    BEKEN_OBJS += $(BEKEN_OUT)/ow/tuya_uf_glue.o
    BEKEN_LIBS += $(BK_UF_ARCHIVE)
    $(BEKEN_OUT)/ow/tuya_uf_glue.o: $(SRCDIR)/driver/fs/tuya_uf_glue.c
    DFLAGS += -L--wrap=strcmp -L--wrap=strncpy
endif
$(BEKEN_OUT)/func/wlan_ui/wlan_ui.o: BEKEN_FLAGS += -DTickType_t=uint32_t
# mcu_ps.c uses two wake-pin helpers without including the GPIO declarations.
$(BEKEN_OUT)/func/power_save/mcu_ps.o: BEKEN_FLAGS += -include gpio_pub.h
$(BEKEN_OUT)/driver/icu/icu.o: BEKEN_FLAGS += -Dicu_init=radio_icu_init
$(filter $(BEKEN_OUT)/driver/ble/% $(BEKEN_OUT)/driver/macphy_bypass/%,$(BEKEN_OBJS)): BEKEN_FLAGS += $(addprefix -I$(BEKEN_SDK)/,$(BEKEN_RF_INC))

$(filter $(BEKEN_OUT)/urt/%,$(BEKEN_OBJS)): $(BEKEN_OUT)/urt/%.o: $(BEKEN_DIR)/%.c
$(filter-out $(BEKEN_OUT)/urt/% $(BEKEN_OUT)/ow/%,$(BEKEN_OBJS)): $(BEKEN_OUT)/%.o: $(BEKEN_SDK)/%.c
$(BEKEN_OBJS): platforms/bk7231/radio.mk
	@mkdir -p $(@D)
	arm-none-eabi-gcc $(BEKEN_FLAGS) -MMD -MP -c $(filter %.c,$^) -o $@

-include $(BEKEN_OBJS:.o=.d)
BK_BEKEN_LIB := $(BEKEN_OUT)/libbeken$(if $(BEKEN_BLE_ON),-ble).a
# Even cached builds must reject a controller with a different heap or IRQ ABI.
.PHONY: check-beken-sdk
check-beken-sdk:
	cd "$(BEKEN_SDK)/lib" && sha256sum -c "$(abspath platforms/bk7231/$(PLATFORM)-wifi.sha256)"
ifeq ($(BK7238_BLE),1)
	cd "$(BK7238_BLE_SDK)" && sha256sum -c "$(abspath platforms/bk7231/bk7238-ble.sha256)"
endif
ifeq ($(BK7231N_BLE),1)
	cd "$(BEKEN_SDK)/lib" && sha256sum -c "$(abspath platforms/bk7231/bk7231n-ble.sha256)"
endif

$(BEKEN_OBJS) $(BK_BEKEN_LIB): | check-beken-sdk
$(BK_BEKEN_LIB): $(BEKEN_OBJS)
	arm-none-eabi-ar rcs $@ $^

DFLAGS += -L--start-group -L$(BK_BEKEN_LIB) $(addprefix -L,$(BEKEN_LIBS)) -L--end-group
