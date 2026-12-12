#ifndef OPENWATT_BL618_LWIP_CC_H
#define OPENWATT_BL618_LWIP_CC_H

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/time.h>

typedef int sys_prot_t;

#define PACK_STRUCT_BEGIN
#define PACK_STRUCT_END
#define PACK_STRUCT_FIELD(x) x
#define PACK_STRUCT_STRUCT __attribute__((packed))
#define LWIP_PLATFORM_DIAG(args) do { printf args; } while (0)
#define LWIP_PLATFORM_ASSERT(message) do { puts(message); abort(); } while (0)

#endif
