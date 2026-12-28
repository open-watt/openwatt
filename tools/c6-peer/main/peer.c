#include <stdio.h>
#include <string.h>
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

// The tester sends "peer <12 hex digits>" over USB. Only that device is counted, and its address is never printed.
static uint8_t peer[6];
static bool watching;
static unsigned requests, others, adverts;
static int strongest = -128;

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
    if (watching)
        ble_gap_disc_cancel();
    if (ble_gap_ext_adv_active(0))
        printf("advertising stop %d\n", ble_gap_ext_adv_stop(0));
    if (state.connected)
        printf("disconnect request %d\n", ble_gap_terminate(conn, BLE_ERR_REM_USER_CONN_TERM));
    puts("fixture ended");
}

static unsigned now_ms(void)
{
    return esp_timer_get_time() / 1000;
}

static void advertise(void);
static int event(struct ble_gap_event *e, void *arg)
{
    switch (e->type) {
    case BLE_GAP_EVENT_CONNECT:
        printf("%u ms: opened status %d\n", now_ms(), e->connect.status);
        if (e->connect.status && !finished) {
            advertise();
            return 0;
        }
        if (finished || !connect_peer(&state)) {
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
        printf("%u ms: ended reason %d\n", now_ms(), e->disconnect.reason);
        puts("detached");
        if (!finished && state.links < max_links)
            advertise();
        else
            stop_peer();
        break;
    case BLE_GAP_EVENT_PHY_UPDATE_COMPLETE:
        printf("%u ms: rate status %d send %u receive %u\n", now_ms(), e->phy_updated.status, e->phy_updated.tx_phy, e->phy_updated.rx_phy);
        break;
    case BLE_GAP_EVENT_DATA_LEN_CHG:
        printf("%u ms: length send %u receive %u\n", now_ms(), e->data_len_chg.max_tx_octets, e->data_len_chg.max_rx_octets);
        break;
    case BLE_GAP_EVENT_CONN_UPDATE:
        printf("%u ms: timing status %d\n", now_ms(), e->conn_update.status);
        break;
    case BLE_GAP_EVENT_SCAN_REQ_RCVD:
        if (watching && !memcmp(e->scan_req_rcvd.scan_addr.val, peer, 6))
            ++requests;
        else
            ++others;
        break;
    case BLE_GAP_EVENT_EXT_DISC:
        if (watching && !memcmp(e->ext_disc.addr.val, peer, 6)) {
            ++adverts;
            if (e->ext_disc.rssi > strongest)
                strongest = e->ext_disc.rssi;
        }
        break;
    case BLE_GAP_EVENT_ADV_COMPLETE:
        if (e->adv_complete.reason)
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
    struct ble_gap_ext_adv_params params = {
        .connectable = 1, .scannable = 1, .legacy_pdu = 1, .scan_req_notif = 1, .own_addr_type = address_type,
        .itvl_min = BLE_GAP_ADV_FAST_INTERVAL1_MIN, .itvl_max = BLE_GAP_ADV_FAST_INTERVAL1_MAX,
        .primary_phy = BLE_HCI_LE_PHY_1M, .secondary_phy = BLE_HCI_LE_PHY_1M, .tx_power = 127
    };
    /* Manufacturer data under the test company. Only a scan response carries it. */
    static const uint8_t marker[] = { 5, 0xff, 0xff, 0xff, 'R', 'F' };
    struct os_mbuf *data = os_msys_get_pkthdr(31, 0), *reply = ble_hs_mbuf_from_flat(marker, sizeof(marker));
    if (!data || !reply || ble_hs_adv_set_fields_mbuf(&fields, data) || ble_gap_ext_adv_configure(0, &params, NULL, event, NULL) ||
        ble_gap_ext_adv_set_data(0, data) || ble_gap_ext_adv_rsp_set_data(0, reply) || ble_gap_ext_adv_start(0, 0, 0))
        stop_peer();
    else
        puts("fixture advertising");
}

static void watch(void)
{
    static char line[24];
    static unsigned used;
    for (int c; (c = getchar()) != EOF;) {
        if (c != '\r' && c != '\n') {
            if (used < sizeof(line) - 1)
                line[used++] = c;
            continue;
        }
        line[used] = 0;
        used = 0;
        unsigned b[6];
        if (watching || sscanf(line, "peer %2x%2x%2x%2x%2x%2x", b, b + 1, b + 2, b + 3, b + 4, b + 5) != 6)
            continue;
        for (int i = 0; i < 6; ++i)
            peer[i] = b[5 - i];
        struct ble_gap_disc_params scan = { .passive = 1, .itvl = 160, .window = 48 };
        int r = ble_gap_disc(address_type, BLE_HS_FOREVER, &scan, event, NULL);
        watching = !r;
        requests = others = 0;
        printf("watching %d\n", r);
    }
    if (watching)
        printf("peer requests %u adverts %u rssi %d, other requests %u\n", requests, adverts, strongest, others);
}

static void on_tick(struct ble_npl_event *event)
{
    if (finished)
        return;
    if (esp_timer_get_time() >= 600000000LL) {
        stop_peer();
        return;
    }
    watch();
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
