#include <stddef.h>
#include <string.h>
#include "rwip.h"

typedef bool (*HostOutput)(const uint8_t *bytes, uint32_t length);

/* Service and HCI transfers run from the same cooperative context. */
static struct
{
    uint8_t *buffer;
    uint32_t remaining;
    rwip_eif_callback done;
    void *context;
    HostOutput host_output;
    bool paused;
} h4;

void ow_ble_h4_set_output(HostOutput output)
{
    h4.host_output = output;
}

uint32_t ow_ble_h4_feed(const uint8_t *bytes, uint32_t length)
{
    uint32_t consumed = 0;
    while (!h4.paused && h4.done && consumed < length)
    {
        uint32_t count = length - consumed;
        if (count > h4.remaining)
            count = h4.remaining;
        memcpy(h4.buffer, bytes + consumed, count);
        consumed += count;
        h4.buffer += count;
        h4.remaining -= count;
        if (h4.remaining == 0)
        {
            rwip_eif_callback done = h4.done;
            h4.done = NULL;
            done(h4.context, RWIP_EIF_STATUS_OK);
        }
    }
    return consumed;
}

static void h4_read(uint8_t *buffer, uint32_t size, rwip_eif_callback done, void *context)
{
    if (h4.done || !size)
    {
        done(context, h4.done ? RWIP_EIF_STATUS_ERROR : RWIP_EIF_STATUS_OK);
        return;
    }
    h4.buffer = buffer;
    h4.remaining = size;
    h4.done = done;
    h4.context = context;
}

static void h4_write(uint8_t *buffer, uint32_t size, rwip_eif_callback done, void *context)
{
    bool delivered = h4.host_output && h4.host_output(buffer, size);
    done(context, delivered ? RWIP_EIF_STATUS_OK : RWIP_EIF_STATUS_ERROR);
}

static void h4_flow_on(void)
{
    h4.paused = false;
}

static bool h4_flow_off(void)
{
    h4.paused = true;
    return true;
}

const struct rwip_eif_api *__wrap_rwip_eif_get(uint8_t index)
{
    static const struct rwip_eif_api transport = { h4_read, h4_write, h4_flow_on, h4_flow_off };
    return index == 0 ? &transport : NULL;
}
