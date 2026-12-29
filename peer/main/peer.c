#include "esp_event.h"
#include "esp_openthread.h"
#include "esp_openthread_cli.h"
#include "esp_ot_config.h"
#include "esp_vfs_eventfd.h"

void app_main(void)
{
    esp_vfs_eventfd_config_t fd = { .max_fds = 3 };
    ESP_ERROR_CHECK(esp_event_loop_create_default());
    ESP_ERROR_CHECK(esp_vfs_eventfd_register(&fd));
    static const esp_openthread_platform_config_t config = {
        .radio_config = ESP_OPENTHREAD_DEFAULT_RADIO_CONFIG(),
        .host_config = ESP_OPENTHREAD_DEFAULT_HOST_CONFIG(),
        .port_config = ESP_OPENTHREAD_DEFAULT_PORT_CONFIG(),
    };
    ESP_ERROR_CHECK(esp_openthread_init(&config));
    esp_openthread_cli_init();
    esp_openthread_cli_create_task();
    ESP_ERROR_CHECK(esp_openthread_launch_mainloop());
}
