// SPIFFS through IDF's VFS and newlib, which is why sdkconfig enables CONFIG_VFS_SUPPORT_IO and _DIR.

#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include "esp_partition.h"
#include "esp_spiffs.h"

#define OW_SPIFFS_ROOT "/spiffs"

// Registration is tracked here: esp_spiffs_mounted() is also true after a format. -1 latches a failed mount.
static int ow_spiffs_last_errno = 0;
static bool ow_spiffs_registered = false;
static int ow_spiffs_mount_state = 0;
static const esp_partition_t *ow_spiffs_partition;

bool ow_spiffs_select(const char *label)
{
    ow_spiffs_partition = esp_partition_find_first(ESP_PARTITION_TYPE_DATA, ESP_PARTITION_SUBTYPE_DATA_SPIFFS, label);
    return ow_spiffs_partition != NULL;
}

bool ow_spiffs_release(void)
{
    if (ow_spiffs_registered && esp_vfs_spiffs_unregister(ow_spiffs_partition->label) != ESP_OK)
        return false;
    ow_spiffs_partition = NULL;
    ow_spiffs_registered = false;
    ow_spiffs_mount_state = 0;
    return true;
}

static bool ow_spiffs_ready(void)
{
    if (ow_spiffs_registered)
        return true;
    if (ow_spiffs_mount_state < 0)
        return false;

    esp_vfs_spiffs_conf_t conf = {
        .base_path = OW_SPIFFS_ROOT,
        .partition_label = ow_spiffs_partition->label,
        .max_files = 4,
        .format_if_mount_failed = false,
    };
    if (esp_vfs_spiffs_register(&conf) != ESP_OK)
    {
        ow_spiffs_mount_state = -1;
        return false;
    }
    ow_spiffs_registered = true;
    return true;
}

static bool ow_spiffs_path(const char *path, size_t path_len, char *buffer, size_t buffer_size)
{
    const size_t root = sizeof(OW_SPIFFS_ROOT) - 1;
    size_t skip = (path_len && path[0] == '/') ? 1 : 0;
    if (root + 1 + (path_len - skip) + 1 > buffer_size)
        return false;
    memcpy(buffer, OW_SPIFFS_ROOT, root);
    buffer[root] = '/';
    memcpy(buffer + root + 1, path + skip, path_len - skip);
    buffer[root + 1 + path_len - skip] = 0;
    return true;
}

int ow_spiffs_open(const char *path, size_t path_len, bool write, bool truncate)
{
    char buffer[128];
    if (!ow_spiffs_ready() || !ow_spiffs_path(path, path_len, buffer, sizeof(buffer)))
        return -1;
    int flags = write ? (O_RDWR | O_CREAT) : O_RDONLY;
    if (write && truncate)
        flags |= O_TRUNC;
    int fd = open(buffer, flags, 0644);
    if (fd < 0)
        ow_spiffs_last_errno = errno;
    return fd;
}

ptrdiff_t ow_spiffs_read(int fd, void *buffer, size_t length)
{
    ptrdiff_t n = read(fd, buffer, length);
    if (n < 0)
        ow_spiffs_last_errno = errno;
    return n;
}

int ow_spiffs_info(uint64_t *total, uint64_t *used)
{
    if (!ow_spiffs_ready())
        return -1;
    size_t t = 0, u = 0;
    esp_err_t err = esp_spiffs_info(ow_spiffs_partition->label, &t, &u);
    *total = t;
    *used = u;
    return err == ESP_OK ? 0 : -1;
}

int ow_spiffs_last_error(void)
{
    return ow_spiffs_last_errno;
}

// SPIFFS is flat: the VFS lists every object name at the mount root.
#define OW_SPIFFS_MAX_SCANS 2

static DIR *ow_spiffs_scans[OW_SPIFFS_MAX_SCANS];

int ow_spiffs_scan_open(void)
{
    if (!ow_spiffs_ready())
        return -1;

    int h = -1;
    for (int i = 0; i < OW_SPIFFS_MAX_SCANS; ++i)
    {
        if (!ow_spiffs_scans[i])
        {
            h = i;
            break;
        }
    }
    if (h < 0)
        return -1;

    DIR *d = opendir(OW_SPIFFS_ROOT);
    if (!d)
    {
        ow_spiffs_last_errno = errno;
        return -1;
    }
    ow_spiffs_scans[h] = d;
    return h;
}

ptrdiff_t ow_spiffs_scan_read(int h, char *name, size_t name_len, uint64_t *size)
{
    if (h < 0 || h >= OW_SPIFFS_MAX_SCANS || !ow_spiffs_scans[h])
        return -1;

    errno = 0;
    struct dirent *e = readdir(ow_spiffs_scans[h]);
    if (!e)
    {
        if (errno)
        {
            ow_spiffs_last_errno = errno;
            return -1;
        }
        return 0;
    }

    size_t len = strlen(e->d_name);
    if (len > name_len)
        len = name_len;
    memcpy(name, e->d_name, len);

    *size = 0;
    char full[128];
    const size_t root = sizeof(OW_SPIFFS_ROOT) - 1;
    if (root + 1 + len + 1 <= sizeof(full))
    {
        memcpy(full, OW_SPIFFS_ROOT, root);
        full[root] = '/';
        memcpy(full + root + 1, e->d_name, len);
        full[root + 1 + len] = '\0';
        struct stat st;
        if (stat(full, &st) == 0)
            *size = (uint64_t)st.st_size;
    }
    return (ptrdiff_t)len;
}

void ow_spiffs_scan_close(int h)
{
    if (h < 0 || h >= OW_SPIFFS_MAX_SCANS || !ow_spiffs_scans[h])
        return;
    closedir(ow_spiffs_scans[h]);
    ow_spiffs_scans[h] = NULL;
}

ptrdiff_t ow_spiffs_write(int fd, const void *data, size_t length)
{
    ptrdiff_t n = write(fd, data, length);
    if (n < 0)
        ow_spiffs_last_errno = errno;
    return n;
}

int ow_spiffs_close(int fd)
{
    int r = close(fd);
    if (r != 0)
        ow_spiffs_last_errno = errno;
    return r;
}

uint64_t ow_spiffs_size(int fd)
{
    struct stat st;
    if (fstat(fd, &st) == 0)
        return (uint64_t)st.st_size;
    ow_spiffs_last_errno = errno;
    return 0;
}

int64_t ow_spiffs_seek(int fd, int64_t offset, int whence)
{
    return lseek(fd, (off_t)offset, whence);
}

int ow_spiffs_truncate(int fd, uint64_t length)
{
    return ftruncate(fd, (off_t)length);
}

int ow_spiffs_sync(int fd)
{
    return fsync(fd);
}

int ow_spiffs_unlink(const char *path, size_t path_len)
{
    char buffer[128];
    if (!ow_spiffs_ready() || !ow_spiffs_path(path, path_len, buffer, sizeof(buffer)))
        return -1;
    return unlink(buffer);
}

int ow_spiffs_rename(const char *from, size_t from_len, const char *to, size_t to_len)
{
    char from_buffer[128], to_buffer[128];
    if (!ow_spiffs_ready() ||
        !ow_spiffs_path(from, from_len, from_buffer, sizeof(from_buffer)) ||
        !ow_spiffs_path(to, to_len, to_buffer, sizeof(to_buffer)))
        return -1;
    return rename(from_buffer, to_buffer);
}

int ow_spiffs_stat(const char *path, size_t path_len, uint64_t *size)
{
    char buffer[128];
    if (!ow_spiffs_ready() || !ow_spiffs_path(path, path_len, buffer, sizeof(buffer)))
        return -1;
    struct stat st;
    if (stat(buffer, &st) != 0)
        return -1;
    *size = (uint64_t)st.st_size;
    return 0;
}

// Erasing the whole partition outlasts the watchdog, so the format runs on its own task and reports through done.
typedef void (*ow_spiffs_format_done)(void *context, int ok);

static ow_spiffs_format_done ow_spiffs_done;
static void *ow_spiffs_done_context;

static void ow_spiffs_format_task(void *argument)
{
    const esp_partition_t *partition = argument;
    esp_err_t err = esp_spiffs_format(partition->label);
    if (err == ESP_OK)
    {
        // Formatting leaves the partition mounted but unregistered, which would block the next registration.
        if (!ow_spiffs_registered && esp_spiffs_mounted(partition->label))
            esp_vfs_spiffs_unregister(partition->label);
        ow_spiffs_mount_state = 0;
    }
    ow_spiffs_done(ow_spiffs_done_context, err == ESP_OK);
    vTaskDelete(NULL);
}

int ow_spiffs_format(ow_spiffs_format_done done, void *context)
{
    ow_spiffs_done = done;
    ow_spiffs_done_context = context;
    return xTaskCreate(ow_spiffs_format_task, "ow-spiffs-fmt", 4096, (void *)ow_spiffs_partition, tskIDLE_PRIORITY + 1, NULL) == pdPASS ? 0 : -1;
}

