#include <stdbool.h>
#include <string.h>
#include "esp_psa_its.h"
#include "freertos/FreeRTOS.h"
#include "ram_its.h"

// One FTD instance. KeyRefManager assigns IDs 1..7 relative to its ITS offset.
// Static storage lasts through Thread restarts within this boot only.
#if CONFIG_MBEDTLS_PSA_ITS_CUSTOM_BACKEND_UID_MIN != 0x20000 || CONFIG_MBEDTLS_PSA_ITS_CUSTOM_BACKEND_UID_MAX != 0x2ffff
#error "Unexpected OpenThread PSA range"
#endif
static struct record {
    bool present;
    size_t size;
    psa_storage_create_flags_t flags;
    unsigned char bytes[512];
} keys[7];

static portMUX_TYPE lock = portMUX_INITIALIZER_UNLOCKED;

static struct record *slot(psa_storage_uid_t uid)
{
    if (uid < 0x20001 || uid > 0x20007) return NULL;
    return &keys[uid - 0x20001];
}

static void clear_record(struct record *key)
{
    volatile unsigned char *p = (volatile unsigned char *)key;
    for (size_t i = 0; i < sizeof(*key); ++i) p[i] = 0;
}

static psa_status_t ram_set(void *ctx, psa_storage_uid_t uid, uint32_t size,
                            const void *data, psa_storage_create_flags_t flags)
{
    struct record *key = slot(uid);
    if (!key || (size && !data)) return PSA_ERROR_INVALID_ARGUMENT;
    if (flags & ~PSA_STORAGE_FLAG_WRITE_ONCE) return PSA_ERROR_NOT_SUPPORTED;
    if (size > sizeof(key->bytes)) return PSA_ERROR_INSUFFICIENT_STORAGE;

    psa_status_t status = PSA_SUCCESS;
    portENTER_CRITICAL(&lock);
    if (key->present && (key->flags & PSA_STORAGE_FLAG_WRITE_ONCE)) {
        status = PSA_ERROR_NOT_PERMITTED;
    } else {
        clear_record(key);
        if (size) memcpy(key->bytes, data, size);
        key->flags = flags;
        key->size = size;
        key->present = true;
    }
    portEXIT_CRITICAL(&lock);
    return status;
}

static psa_status_t ram_get(void *ctx, psa_storage_uid_t uid, uint32_t offset,
                            uint32_t size, void *data, size_t *actual)
{
    struct record *key = slot(uid);
    if (actual) *actual = 0;
    if (!key || (size && !data)) return PSA_ERROR_INVALID_ARGUMENT;
    psa_status_t status = PSA_SUCCESS;
    portENTER_CRITICAL(&lock);
    if (!key->present) {
        status = PSA_ERROR_DOES_NOT_EXIST;
    } else if (offset > key->size || size > key->size - offset) {
        status = PSA_ERROR_INVALID_ARGUMENT;
    } else {
        if (size) memcpy(data, key->bytes + offset, size);
        if (actual) *actual = size;
    }
    portEXIT_CRITICAL(&lock);
    return status;
}

static psa_status_t ram_info(void *ctx, psa_storage_uid_t uid, struct psa_storage_info_t *info)
{
    struct record *key = slot(uid);
    if (!key || !info) return PSA_ERROR_INVALID_ARGUMENT;
    psa_status_t status = PSA_ERROR_DOES_NOT_EXIST;
    portENTER_CRITICAL(&lock);
    if (key->present) {
        *info = (struct psa_storage_info_t){ .size = key->size, .flags = key->flags };
        status = PSA_SUCCESS;
    }
    portEXIT_CRITICAL(&lock);
    return status;
}

static psa_status_t ram_remove(void *ctx, psa_storage_uid_t uid)
{
    struct record *key = slot(uid);
    if (!key) return PSA_ERROR_INVALID_ARGUMENT;
    psa_status_t status = PSA_SUCCESS;
    portENTER_CRITICAL(&lock);
    if (!key->present) status = PSA_ERROR_DOES_NOT_EXIST;
    else if (key->flags & PSA_STORAGE_FLAG_WRITE_ONCE) status = PSA_ERROR_NOT_PERMITTED;
    else clear_record(key);
    portEXIT_CRITICAL(&lock);
    return status;
}

bool ram_its_register(void)
{
    static const esp_psa_its_custom_ops_t ops = {
        .set = ram_set, .get = ram_get, .get_info = ram_info, .remove = ram_remove,
    };
    return esp_psa_its_register_custom_backend(&ops) == PSA_SUCCESS;
}

bool ram_its_has_network_key(void)
{
    struct psa_storage_info_t info;
    return ram_info(NULL, 0x20001, &info) == PSA_SUCCESS && info.size != 0;
}
