#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>

extern void ow_uf_log(const char *message, size_t length);

// UF only uses these on short file names. Keep the byte loops in Thumb even when the SDK builds in ARM mode.
__attribute__((target("thumb")))
int __wrap_strcmp(const char *left, const char *right)
{
    unsigned char a, b;
    do
    {
        a = (unsigned char)*left++;
        b = (unsigned char)*right++;
    } while (a && a == b);
    return (int)a - (int)b;
}

__attribute__((target("thumb")))
char *__wrap_strncpy(char *dest, const char *source, size_t count)
{
    char *out = dest;
    while (count--)
    {
        char value = *source;
        *out++ = value;
        source += value != 0;
    }
    return dest;
}

int PrintErrLog(const char *format, ...)
{
    char message[128];
    va_list args;
    va_start(args, format);
    int count = vsnprintf(message, sizeof(message), format, args);
    va_end(args);
    if (count > 0)
    {
        size_t length = (size_t)count;
        if (length >= sizeof(message))
            length = sizeof(message) - 1;
        ow_uf_log(message, length);
    }
    return count;
}
