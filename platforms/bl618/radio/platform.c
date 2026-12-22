#include <errno.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

extern int _write(int fd, const void *buf, size_t length);

static int radio_putc(char c, FILE *stream)
{
    (void)stream;
    return _write(1, &c, 1) == 1 ? (unsigned char)c : _FDEV_ERR;
}

static FILE console = FDEV_SETUP_STREAM(radio_putc, NULL, NULL, _FDEV_SETUP_WRITE);
FILE *const stdout = &console;

void putstring(const char *s)
{
    _write(1, s, strlen(s));
}

int open(const char *path, int flags, ...)
{
    (void)path;
    (void)flags;
    errno = ENOENT;
    return -1;
}

uintptr_t bflb_irq_save(void)
{
    uintptr_t saved;
    __asm__ volatile ("csrrci %0,mstatus,8" : "=r"(saved) :: "memory");
    return saved;
}

void bflb_irq_restore(uintptr_t saved)
{
    if (saved & 8)
        __asm__ volatile ("csrsi mstatus,8" ::: "memory");
}

void arch_delay_us(uint32_t us)
{
    uint32_t start, now;
    __asm__ volatile ("rdtime %0" : "=r"(start));
    do {
        __asm__ volatile ("rdtime %0" : "=r"(now));
    } while ((uint32_t)(now - start) < us);
}

int arch_memcmp(const void *a, const void *b, size_t length)
{
    return memcmp(a, b, length);
}

struct netif;

void dhcpd_start(struct netif *interface)
{
    (void)interface;
    const char unexpected[] = "BL618 vendor Wi-Fi unexpectedly requested DHCP\r\n";
    _write(1, unexpected, sizeof unexpected - 1);
}

extern int __real_rfparam_init(uint32_t base, void *parameters, uint32_t apply);

static __attribute__((noinline, section(".ramfunc"))) void use_crystal_for_flash(void)
{
    volatile uint32_t *const sf_cfg = (volatile uint32_t *)0x20000170;
    const uint32_t enable = 1u << 11;
    const uint32_t source_mask = 15u << 12;
    const uint32_t divider_mask = 7u << 8;
    *sf_cfg &= ~enable;
    *sf_cfg = (*sf_cfg & ~(source_mask | divider_mask)) | (1u << 14);
    *sf_cfg |= enable;
    __asm__ volatile ("fence iorw, iorw; .option push; .option arch, +zifencei; fence.i; .option pop" ::: "memory");
}

static __attribute__((noinline, section(".ramfunc"))) uint32_t set_cpu_root_clock(uint32_t source)
{
    volatile uint32_t *const hbn_glb = (volatile uint32_t *)0x2000f030;
    const uint32_t previous = *hbn_glb & 3u;
    *hbn_glb = (*hbn_glb & ~3u) | source;
    __asm__ volatile ("fence iorw, iorw; nop; nop; nop; nop; nop; nop; nop; nop" ::: "memory");
    return previous;
}


static bool calibrating;

int __wrap_rfparam_init(uint32_t base, void *parameters, uint32_t apply)
{
    use_crystal_for_flash();
    uint32_t previous = set_cpu_root_clock(1);
    calibrating = true;
    int result = __real_rfparam_init(base, parameters, apply);
    calibrating = false;
    set_cpu_root_clock(previous);
    return result;
}

extern void __real_udelay(uint32_t us);

void __wrap_udelay(uint32_t us)
{
    if (!calibrating) {
        __real_udelay(us);
        return;
    }
    // During RF calibration the core runs directly from the M0P's 40 MHz crystal.
    uint32_t start, now;
    __asm__ volatile ("csrr %0,mcycle" : "=r"(start));
    do {
        __asm__ volatile ("csrr %0,mcycle" : "=r"(now));
    } while ((uint32_t)(now - start) < 40u * us);
}

// With on-chip HCI there are no controller UART transfers to drain.
void btble_uart_finish_transfers(void) {}
