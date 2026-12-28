#include <stdio.h>
#include <string.h>
#include "esp_attr.h"
#include "esp_err.h"
#include "esp_ieee802154.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

// Sends numbered data frames to 0x7239 and counts acknowledgements and echoes. The radio acknowledges the echoes itself.
#define CHANNEL 25
#define PAN 0xa67b
#define SELF 0x3800
#define PEER 0x7239
#define PAYLOAD 48
#define TRIES 4
#define RUN_US 1800000000LL

static uint8_t frame[1 + 9 + PAYLOAD + 2];
static volatile int result;
static volatile uint32_t echo_count, repeat_count, bad_count;
static volatile int echoed = -1;
static volatile int rssi_sum;

static void IRAM_ATTR rx_done(uint8_t *f, esp_ieee802154_frame_info_t *info)
{
    if (f[0] == sizeof(frame) - 1 && (f[1] & 7) == 1 && f[8] == (PEER & 255) && f[9] == PEER >> 8 && f[3] == frame[3]) {
        if (echoed == f[3])
            ++repeat_count;
        else {
            bool same = true;
            for (int i = 10; i < 10 + PAYLOAD; ++i)
                same &= f[i] == frame[i];
            if (same) {
                ++echo_count;
                rssi_sum += info->rssi;
            } else
                ++bad_count;
            echoed = f[3];
        }
    }
    esp_ieee802154_receive_handle_done(f);
}

static void IRAM_ATTR tx_done(const uint8_t *f, const uint8_t *ack, esp_ieee802154_frame_info_t *info)
{
    result = ack ? 1 : 2;
    if (ack)
        esp_ieee802154_receive_handle_done(ack);
}

static void IRAM_ATTR tx_failed(const uint8_t *f, esp_ieee802154_tx_error_t error)
{
    result = 16 + error;
}

void app_main(void)
{
    puts("wpan fixture");
    esp_ieee802154_event_cb_list_t cbs = { .rx_done_cb = rx_done, .tx_done_cb = tx_done, .tx_failed_cb = tx_failed };
    ESP_ERROR_CHECK(esp_ieee802154_event_callback_list_register(cbs));
    ESP_ERROR_CHECK(esp_ieee802154_enable());
    ESP_ERROR_CHECK(esp_ieee802154_set_channel(CHANNEL));
    ESP_ERROR_CHECK(esp_ieee802154_set_panid(PAN));
    ESP_ERROR_CHECK(esp_ieee802154_set_short_address(SELF));
    ESP_ERROR_CHECK(esp_ieee802154_set_promiscuous(false));
    ESP_ERROR_CHECK(esp_ieee802154_set_rx_when_idle(true));
    ESP_ERROR_CHECK(esp_ieee802154_receive());
    const uint8_t head[] = { sizeof(frame) - 1, 0x61, 0x88, 0, PAN & 255, PAN >> 8, PEER & 255, PEER >> 8, SELF & 255, SELF >> 8 };
    memcpy(frame, head, sizeof(head));
    puts("wpan ready");
    uint32_t sent = 0, first = 0, acked = 0, errors[8] = { 0 };
    TickType_t wake = xTaskGetTickCount();
    while (esp_timer_get_time() < RUN_US) {
        uint8_t seq = sent;
        echoed = -1;
        frame[3] = seq;
        for (int i = 0; i < PAYLOAD; ++i)
            frame[10 + i] = seq * 7 + i;
        ++sent;
        for (int n = 0; n < TRIES; ++n) {
            result = 0;
            if (esp_ieee802154_transmit(frame, true) == ESP_OK)
                for (int i = 0; i < 20 && !result; ++i)
                    vTaskDelay(1);
            if (result == 1) {
                ++acked;
                first += n == 0;
                break;
            }
            if (result >= 16)
                ++errors[(result - 16) & 7];
            vTaskDelay(1);
        }
        vTaskDelayUntil(&wake, pdMS_TO_TICKS(100));
        if (sent % 100 == 0) {
            printf("sent %lu first %lu acked %lu echoed %lu repeats %lu bad %lu rssi %d errors", (unsigned long)sent, (unsigned long)first,
                   (unsigned long)acked, (unsigned long)echo_count, (unsigned long)repeat_count, (unsigned long)bad_count,
                   echo_count ? rssi_sum / (int)echo_count : 0);
            for (int i = 0; i < 8; ++i)
                printf(" %lu", (unsigned long)errors[i]);
            puts("");
        }
    }
    esp_ieee802154_disable();
    puts("fixture ended");
}
