#include "esp_memory_utils.h"

bool ow_memory_internal(const void *ptr)
{
    return esp_ptr_internal(ptr);
}
