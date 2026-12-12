#ifndef OPENWATT_BL618_SYS_ARCH_H
#define OPENWATT_BL618_SYS_ARCH_H

typedef struct OpenWattSemaphore *sys_sem_t;
typedef struct OpenWattMutex *sys_mutex_t;
typedef struct OpenWattQueue *sys_mbox_t;
typedef struct OpenWattTask *sys_thread_t;

#define SYS_SEM_NULL ((sys_sem_t)0)
#define SYS_MBOX_NULL ((sys_mbox_t)0)

#endif
