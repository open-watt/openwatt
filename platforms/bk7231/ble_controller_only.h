#include "rwip_config.h"

/* Keep the controller ABI and H4 transport from this SDK build. Compile the
 * source-provided platform initialization in its external-host mode. */
#undef CFG_HOST
#undef CFG_APP
#undef BLE_HOST_PRESENT
#undef BLE_APP_PRESENT
#define BLE_HOST_PRESENT 0
#define BLE_APP_PRESENT 0

/* rwip_config.h set these before the selection above. Keep the heap IDs from
 * the blob's headers and exclude the host-specific allocations. */
#undef BLEHL_HEAP_MSG_SIZE_
#undef BLEHL_HEAP_ENV_SIZE_
#undef BLEHL_HEAP_DB_SIZE_
#define BLEHL_HEAP_MSG_SIZE_ 0
#define BLEHL_HEAP_ENV_SIZE_ 0
#define BLEHL_HEAP_DB_SIZE_ 0
