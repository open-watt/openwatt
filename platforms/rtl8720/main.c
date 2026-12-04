#include "FreeRTOS.h"
#include "task.h"

extern int openwatt_main(void);

#define OPENWATT_STACK_WORDS 4096

static void openwatt_task(void* arg)
{
    (void)arg;
    openwatt_main();
    vTaskDelete(NULL);
}

/* ambd_sdk project_hp calls main() on KM4 after the KM0 boot handoff. */
int main(void)
{
    xTaskCreate(openwatt_task, "openwatt", OPENWATT_STACK_WORDS, NULL, tskIDLE_PRIORITY + 1, NULL);
    vTaskStartScheduler();
    for (;;)
        ;
}
