#include <stdio.h>
#include <string.h>
#include <stdatomic.h>
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "driver/usb_serial_jtag.h"
#include "esp_wifi.h"
#include "esp_event.h"
#include "esp_netif.h"
#include "esp_timer.h"
#include "esp_log.h"
#include "ping/ping_sock.h"
#include "lwip/inet.h"

static void wipe(void *p,size_t n) { volatile char *q=p; while(n--) *q++=0; }
static esp_netif_t *sta;
static atomic_bool armed, connected, leased;
static atomic_int start_ms;
static int ms(void) { return (int)(esp_timer_get_time()/1000); }

static void line(const char *s)
{
    usb_serial_jtag_write_bytes(s, strlen(s), pdMS_TO_TICKS(150));
}

static void off(void)
{
    if (atomic_exchange(&armed, false)) {
        ESP_ERROR_CHECK(esp_wifi_stop());
        ESP_ERROR_CHECK(esp_wifi_deinit());
    }
    line("OFF\n");
}

static void limit(void *arg)
{
    vTaskDelay(pdMS_TO_TICKS(840000));
    off();
    vTaskDelete(NULL);
}

static void event(void *ctx, esp_event_base_t base, int32_t id, void *data)
{
    char buf[128];
    if (!armed) return;
    if (base == WIFI_EVENT && id == WIFI_EVENT_STA_CONNECTED) {
        connected = true;
        wifi_event_sta_connected_t *ev = data;
        if (ev->channel != 1 || ev->authmode != WIFI_AUTH_WPA2_PSK) line("BADLINK\n");
    } else if (base == WIFI_EVENT && id == WIFI_EVENT_STA_DISCONNECTED) {
        wifi_event_sta_disconnected_t *ev = data;
        snprintf(buf, sizeof buf, "DOWN %u %d %d %d\n", (unsigned)ev->reason,
                 ms()-start_ms, (int)leased, (int)connected);
        line(buf);
    } else if (base == IP_EVENT && id == IP_EVENT_STA_GOT_IP) {
        ip_event_got_ip_t *ev = data;
        leased = true;
        snprintf(buf, sizeof buf, "IP " IPSTR " " IPSTR " " IPSTR "\n",
                 IP2STR(&ev->ip_info.ip), IP2STR(&ev->ip_info.netmask), IP2STR(&ev->ip_info.gw));
        line(buf);
    }
}

static void done(esp_ping_handle_t h, void *arg)
{
    uint32_t tx=0, rx=0;
    esp_ping_get_profile(h, ESP_PING_PROF_REQUEST, &tx, sizeof tx);
    esp_ping_get_profile(h, ESP_PING_PROF_REPLY, &rx, sizeof rx);
    char buf[40];
    snprintf(buf, sizeof buf, "PING %lu %lu\n", (unsigned long)tx, (unsigned long)rx);
    esp_ping_delete_session(h);
    line(buf);
}

static void command(char *s)
{
    if (!strcmp(s,"off")) { off(); return; }
    if (!strcmp(s,"ready")) { line("C5STA1\n"); return; }
    if (!strcmp(s,"arm") && !armed) {
        if (xTaskCreate(limit,"limit",4096,NULL,8,NULL)!=pdPASS) { line("FAIL\n"); return; }
        armed = true;
        ESP_ERROR_CHECK(esp_wifi_start());
        ESP_ERROR_CHECK(esp_wifi_set_ps(WIFI_PS_NONE));
        line("ARMED\n");
        return;
    }
    if (!armed) { line("FAIL\n"); return; }
    if (!strncmp(s,"join ",5)) {
        char *name=s+5, *key=strchr(name,' ');
        if (!key || key==name || key-name>31 || strlen(key+1)<8 || strlen(key+1)>63) { line("FAIL\n"); return; }
        *key++=0;
        wifi_config_t cfg={0};
        memcpy(cfg.sta.ssid,name,strlen(name));
        memcpy(cfg.sta.password,key,strlen(key));
        cfg.sta.threshold.authmode=WIFI_AUTH_WPA2_PSK;
        cfg.sta.channel=1;
        cfg.sta.failure_retry_cnt=0;
        ESP_ERROR_CHECK(esp_wifi_set_config(WIFI_IF_STA,&cfg));
        wipe(&cfg,sizeof cfg);
        leased=false;
        connected=false;
        start_ms=ms();
        if (esp_wifi_connect()!=ESP_OK) line("FAIL\n");
        return;
    }
    if (!strcmp(s,"leave")) {
        if (esp_wifi_disconnect()!=ESP_OK) line("FAIL\n");
        return;
    }
    if (!strncmp(s,"ping 192.168.239.",17) && strlen(s)==18 && s[17]>='1' && s[17]<='9') {
        esp_ping_config_t cfg=ESP_PING_DEFAULT_CONFIG();
        cfg.count=5;
        cfg.interval_ms=1000;
        cfg.timeout_ms=900;
        cfg.interface=esp_netif_get_netif_impl_index(sta);
        esp_ping_callbacks_t cb={.on_ping_end=done};
        esp_ping_handle_t h;
        if ((int)cfg.interface<=0 || !ipaddr_aton(s+5,&cfg.target_addr) ||
            esp_ping_new_session(&cfg,&cb,&h)!=ESP_OK || esp_ping_start(h)!=ESP_OK) line("FAIL\n");
        return;
    }
    line("FAIL\n");
}

void app_main(void)
{
    esp_log_level_set("*",ESP_LOG_NONE);
    usb_serial_jtag_driver_config_t usb=USB_SERIAL_JTAG_DRIVER_CONFIG_DEFAULT();
    ESP_ERROR_CHECK(usb_serial_jtag_driver_install(&usb));
    ESP_ERROR_CHECK(esp_netif_init());
    ESP_ERROR_CHECK(esp_event_loop_create_default());
    sta=esp_netif_create_default_wifi_sta();
    wifi_init_config_t init=WIFI_INIT_CONFIG_DEFAULT();
    init.nvs_enable=0;
    ESP_ERROR_CHECK(esp_wifi_init(&init));
    ESP_ERROR_CHECK(esp_wifi_set_storage(WIFI_STORAGE_RAM));
    ESP_ERROR_CHECK(esp_wifi_set_mode(WIFI_MODE_STA));
    ESP_ERROR_CHECK(esp_event_handler_register(WIFI_EVENT,ESP_EVENT_ANY_ID,event,NULL));
    ESP_ERROR_CHECK(esp_event_handler_register(IP_EVENT,IP_EVENT_STA_GOT_IP,event,NULL));
    char s[110]={0};
    size_t n=0;
    for (;;) {
        char c;
        if (usb_serial_jtag_read_bytes(&c,1,pdMS_TO_TICKS(100))!=1) continue;
        if (c=='\n') {
            s[n]=0;
            command(s);
            wipe(s,sizeof s);
            n=0;
        } else if (n<sizeof s-1) s[n++]=c;
        else { off(); return; }
    }
}
