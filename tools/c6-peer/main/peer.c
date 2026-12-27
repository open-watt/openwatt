#include <stdio.h>
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "nimble/nimble_port.h"
#include "host/ble_hs.h"
#include "host/ble_hs_mbuf.h"
#include "services/gap/ble_svc_gap.h"
#include "services/gatt/ble_svc_gatt.h"
#include "state.h"

#if CONFIG_BT_NIMBLE_NVS_PERSIST || CONFIG_ESP_PHY_CALIBRATION_AND_DATA_STORAGE || CONFIG_ESP_PHY_INIT_DATA_IN_PARTITION
#error Persistent storage is forbidden
#endif

#define PEER_UUID(i) BLE_UUID128_INIT(1,0,0x1e,0xab,0x57,0x0e,0x7a,0x9d,0x0e,0x4c,0x1e,0x5a,i,0xf0,0xe1,0x0b)
static const ble_uuid128_t id[] = { PEER_UUID(0), PEER_UUID(1), PEER_UUID(2), PEER_UUID(3) };
static struct peer state = { .mode = 7 };
static uint16_t counter_handle, conn;
static uint8_t address_type;
static struct ble_npl_callout timer;
static bool finished;

static int access_value(uint16_t connection, uint16_t handle, struct ble_gatt_access_ctxt *ctx, void *arg)
{
    unsigned index = (uintptr_t)arg;
    uint8_t value;
    if (finished || !state.connected || conn != connection)
        return BLE_ATT_ERR_UNLIKELY;
    if (ctx->op == BLE_GATT_ACCESS_OP_READ_CHR) {
        value = index == 1 ? 42 : index == 2 ? state.counter : state.mode;
        printf("read %u %u\n", index, value);
        return os_mbuf_append(ctx->om, &value, 1) ? BLE_ATT_ERR_INSUFFICIENT_RES : 0;
    }
    if (index != 3 || ctx->op != BLE_GATT_ACCESS_OP_WRITE_CHR)
        return BLE_ATT_ERR_WRITE_NOT_PERMITTED;
    unsigned len = OS_MBUF_PKTLEN(ctx->om);
    if (len != 1 || os_mbuf_copydata(ctx->om, 0, 1, &value))
        return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
    if (!set_mode(&state, len, value))
        return BLE_ATT_ERR_UNLIKELY;
    puts("mode 9 accepted");
    return 0;
}

static const struct ble_gatt_chr_def chars[] = {
    { .uuid = &id[1].u, .access_cb = access_value, .arg = (void *)1, .flags = BLE_GATT_CHR_F_READ },
    { .uuid = &id[2].u, .access_cb = access_value, .arg = (void *)2, .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_NOTIFY, .val_handle = &counter_handle },
    { .uuid = &id[3].u, .access_cb = access_value, .arg = (void *)3, .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_WRITE },
    { 0 }
};
static const struct ble_gatt_svc_def services[] = {
    { .type = BLE_GATT_SVC_TYPE_PRIMARY, .uuid = &id[0].u, .characteristics = chars },
    { 0 }
};

static void stop_peer(void)
{
    if (finished)
        return;
    finished = true;
    if (ble_gap_adv_active())
        printf("advertising stop %d\n", ble_gap_adv_stop());
    if (state.connected)
        printf("disconnect request %d\n", ble_gap_terminate(conn, BLE_ERR_REM_USER_CONN_TERM));
    puts("fixture ended");
}

static void advertise(void);
static int event(struct ble_gap_event *e, void *arg)
{
    switch (e->type) {
    case BLE_GAP_EVENT_CONNECT:
        if (e->connect.status || finished || !connect_peer(&state)) {
            stop_peer();
            return 0;
        }
        conn = e->connect.conn_handle;
        printf("link %u\n", state.links);
        break;
    case BLE_GAP_EVENT_SUBSCRIBE:
        if (e->subscribe.conn_handle == conn && e->subscribe.attr_handle == counter_handle) {
            state.subscribed = e->subscribe.cur_notify;
            printf("subscribed %u\n", (unsigned)state.subscribed);
        }
        break;
    case BLE_GAP_EVENT_DISCONNECT:
        disconnect_peer(&state);
        puts("detached");
        if (!finished && state.links == 1)
            advertise();
        else
            stop_peer();
        break;
    case BLE_GAP_EVENT_ADV_COMPLETE:
        stop_peer();
        break;
    }
    return 0;
}

static void advertise(void)
{
    struct ble_hs_adv_fields fields = {
        .flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP,
        .uuids128 = id, .num_uuids128 = 1, .uuids128_is_complete = 1
    };
    struct ble_gap_adv_params params = {
        .conn_mode = BLE_GAP_CONN_MODE_UND, .disc_mode = BLE_GAP_DISC_MODE_GEN
    };
    if (ble_gap_adv_set_fields(&fields) || ble_gap_adv_start(address_type, NULL, 600000, &params, event, NULL))
        stop_peer();
    else
        puts("fixture advertising");
}

static void on_tick(struct ble_npl_event *event)
{
    if (finished)
        return;
    if (esp_timer_get_time() >= 600000000LL) {
        stop_peer();
        return;
    }
    if (tick(&state)) {
        struct os_mbuf *om = ble_hs_mbuf_from_flat(&state.counter, 1);
        if (!om || ble_gatts_notify_custom(conn, counter_handle, om)) {
            stop_peer();
            return;
        }
        printf("counter queued %u\n", state.counter);
    }
    if (ble_npl_callout_reset(&timer, ble_npl_time_ms_to_ticks32(2000)))
        stop_peer();
}

static void sync_peer(void)
{
    if (finished || ble_hs_id_infer_auto(0, &address_type) ||
        ble_npl_callout_init(&timer, nimble_port_get_dflt_eventq(), on_tick, NULL) ||
        ble_npl_callout_reset(&timer, ble_npl_time_ms_to_ticks32(2000))) {
        stop_peer();
        return;
    }
    advertise();
}

static void failed(int reason)
{
    finished = true;
    printf("host reset %d\n", reason);
}

void app_main(void)
{
    puts("volatile GATT fixture");
    if (nimble_port_init() != ESP_OK)
        return;
    ble_hs_cfg.sync_cb = sync_peer;
    ble_hs_cfg.reset_cb = failed;
    ble_svc_gap_init();
    ble_svc_gatt_init();
    if (ble_gatts_count_cfg(services) || ble_gatts_add_svcs(services)) {
        puts("registration failed");
        return;
    }
    nimble_port_run();
}
