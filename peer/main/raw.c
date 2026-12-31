#include <stdio.h>
#include <unistd.h>
#include "esp_ieee802154.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

static uint8_t frame[] = {17,0x41,0x98,0,0x7b,0xa6,0xff,0xff,0x06,0xc6,'O','W','6','7',0,0,0,0};
static volatile int result;
void esp_ieee802154_transmit_done(const uint8_t *f,const uint8_t *ack,esp_ieee802154_frame_info_t *info)
{
    if (ack) esp_ieee802154_receive_handle_done(ack);
    result=(f==frame && !ack)?1:-1;
}
void esp_ieee802154_transmit_failed(const uint8_t *f,esp_ieee802154_tx_error_t err)
{
    result=(f==frame && err==ESP_IEEE802154_TX_ERR_CCA_BUSY)?2:-1;
}
static bool arm(void)
{
    const char *want="LONGGO!";
    int64_t limit=esp_timer_get_time()+20000000;
    puts("LONG677 READY");
    fflush(stdout);
    while (esp_timer_get_time()<limit) {
        char c;
        if (read(STDIN_FILENO,&c,1)==1) {
            if (c!=*want++) return false;
            if (!*want) return esp_timer_get_time()<limit;
        } else vTaskDelay(1);
    }
    return false;
}
void app_main(void)
{
    if (!arm()) {puts("DISARMED");return;}
    if (esp_ieee802154_enable()!=ESP_OK) {puts("ENABLE FAILED");return;}
    unsigned sent=0,busy=0;
    if (esp_ieee802154_set_rx_when_idle(false)!=ESP_OK ||
        esp_ieee802154_set_channel(25)!=ESP_OK || esp_ieee802154_get_channel()!=25 ||
        esp_ieee802154_set_txpower(0)!=ESP_OK) goto end;
    puts("LONG677 START");
    fflush(stdout);
    int64_t start=esp_timer_get_time();
    for (unsigned n=0;n<9000;n++) {
        int64_t due=start+100000LL*n;
        while (esp_timer_get_time()<due) vTaskDelay(1);
        if (esp_timer_get_time()-due>30000) break;
        frame[3]=frame[14]=(uint8_t)n;
        frame[15]=(uint8_t)(n>>8);
        result=0;
        if (esp_ieee802154_transmit(frame,true)!=ESP_OK) break;
        while (!result && esp_timer_get_time()<due+80000) vTaskDelay(1);
        if (result==1) sent++;
        else if (result==2) busy++;
        else break;
        if ((n+1)%100==0) {
            printf("COUNT %u %u %u\n",n+1,sent,busy);
            fflush(stdout);
        }
    }
end:
    if (esp_ieee802154_sleep()!=ESP_OK || esp_ieee802154_disable()!=ESP_OK) puts("STOP FAILED");
    else printf("LONG677 OFF %u %u\n",sent,busy);
    fflush(stdout);
}
