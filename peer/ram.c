#include <string.h>
#include "openthread/instance.h"
#include "openthread/platform/settings.h"

// The bench starts with a new dataset on each boot. Nothing goes to NVS.
static struct record {
    uint16_t key, len;
    uint8_t data[512];
} records[32];
static size_t count;

void esp_openthread_set_storage_name(const char *name) {}
void otPlatSettingsInit(otInstance *inst, const uint16_t *sensitive, uint16_t length) {}
void otPlatSettingsWipe(otInstance *inst)
{
    memset(records, 0, sizeof records);
    count = 0;
}
void otPlatSettingsDeinit(otInstance *inst) { otPlatSettingsWipe(inst); }

otError otPlatSettingsGet(otInstance *inst, uint16_t key, int index, uint8_t *value, uint16_t *length)
{
    for (size_t i=0; i<count; i++) {
        struct record *r = &records[i];
        if (r->key != key || index-- != 0) continue;
        if (length) {
            if (value) memcpy(value, r->data, *length < r->len ? *length : r->len);
            *length = r->len;
        }
        return OT_ERROR_NONE;
    }
    return OT_ERROR_NOT_FOUND;
}

otError otPlatSettingsDelete(otInstance *inst, uint16_t key, int index)
{
    size_t before = count;
    const int all = index == -1;
    for (size_t i=0; i<count;) {
        if (records[i].key != key || (index>=0 && index-- != 0)) {
            i++;
            continue;
        }
        count--;
        memmove(&records[i], &records[i+1], (count-i)*sizeof records[0]);
        memset(&records[count], 0, sizeof records[0]);
        if (!all) break;
    }
    return before == count ? OT_ERROR_NOT_FOUND : OT_ERROR_NONE;
}

otError otPlatSettingsAdd(otInstance *inst, uint16_t key, const uint8_t *value, uint16_t length)
{
    if (count==32 || length>512) return OT_ERROR_NO_BUFS;
    struct record *r = &records[count++];
    r->key=key;
    r->len=length;
    if (length) memcpy(r->data,value,length);
    return OT_ERROR_NONE;
}
otError otPlatSettingsSet(otInstance *inst, uint16_t key, const uint8_t *value, uint16_t length)
{
    if (length>512) return OT_ERROR_NO_BUFS;
    otPlatSettingsDelete(inst,key,-1);
    return otPlatSettingsAdd(inst,key,value,length);
}
