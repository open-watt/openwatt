#include "include.h"
#include "intc_pub.h"
#include "rwip.h"
#include "rwble.h"
#include "ble.h"
#include "ble_pub.h"

extern void ow_ble_ready(void);
extern void ble_set_power_up(uint32_t up);
extern void ble_clk_power_up(uint32_t up);
extern void ble_sys_mode_init(uint8_t mode);
extern void bdaddr_env_init(void);
extern void ble_intc_enable(uint32_t enable);
extern bool hci_ext_host;

static void controller_irq(void)
{
    rwip_isr();
    ow_ble_ready();
}

static void radio_irq(void)
{
    rwble_isr();
    ow_ble_ready();
}

void ow_ble_scan_start(void)
{
    ble_set_power_up(1);
    ble_clk_power_up(1);
    ble_sys_mode_init(NORMAL_MODE);
    bdaddr_env_init();
    volatile uint32_t *pta = (volatile uint32_t *)0x800008;
#if defined(CFG_PTA_SWITCH_RF_EN) && CFG_PTA_SWITCH_RF_EN == 0
    *pta &= ~(1u << 24);
#else
    *pta |= 1u << 24;
#endif
#if NVDS_SUPPORT
    nvds_init();
#endif
    intc_service_register(FIQ_BLE, PRI_FIQ_BLE, radio_irq);
    intc_service_register(FIQ_BTDM, PRI_FIQ_BTDM, controller_irq);
    rwip_init(0);
    hci_ext_host = true;
    ble_intc_enable(1);
}
