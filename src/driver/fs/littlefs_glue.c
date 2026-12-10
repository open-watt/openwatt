// littlefs has no file descriptors, so a handle table maps small integers onto lfs_file_t.

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#include "lfs.h"

#define OW_LFS_READ_SIZE      16
#define OW_LFS_PROG_SIZE      16
#define OW_LFS_CACHE_SIZE    256
#define OW_LFS_LOOKAHEAD_SIZE 32
#define OW_LFS_BLOCK_CYCLES  500
#define OW_LFS_MAX_FILES       8
#define OW_LFS_NAME_MAX      127
#define OW_LFS_MAX_DIRS        2

// Distinct from every LFS_ERR_*, so an exhausted handle table is not misread as a filesystem fault.
#define OW_LFS_ERR_NO_HANDLES (-1000)

extern void *ow_littlefs_flash_region(uint32_t *size, uint32_t *erase_size, uint32_t *program_size);
extern bool ow_littlefs_flash_read(void *context, uint32_t offset, void *buffer, uint32_t size);
extern bool ow_littlefs_flash_program(void *context, uint32_t offset, const void *data, uint32_t size);
extern bool ow_littlefs_flash_erase(void *context, uint32_t offset, uint32_t size);
extern bool ow_littlefs_flash_sync(void *context);

static lfs_t ow_lfs;
static bool ow_lfs_configured;
static bool ow_lfs_mounted;
static int ow_lfs_mount_state;      // -1 latches a failed mount until a format
static int ow_lfs_last_error;

static uint8_t ow_lfs_read_buffer[OW_LFS_CACHE_SIZE];
static uint8_t ow_lfs_prog_buffer[OW_LFS_CACHE_SIZE];
static uint8_t ow_lfs_lookahead_buffer[OW_LFS_LOOKAHEAD_SIZE];

static struct
{
    lfs_file_t file;
    uint8_t buffer[OW_LFS_CACHE_SIZE];
    struct lfs_file_config config;
    bool used;
} ow_lfs_files[OW_LFS_MAX_FILES];

static struct
{
    lfs_dir_t dir;
    bool used;
} ow_lfs_dirs[OW_LFS_MAX_DIRS];

static struct lfs_config ow_lfs_config;


static int ow_lfs_bd_read(const struct lfs_config *c, lfs_block_t block, lfs_off_t off, void *buffer, lfs_size_t size)
{
    return ow_littlefs_flash_read(c->context, block * c->block_size + off, buffer, size) ? 0 : LFS_ERR_IO;
}

static int ow_lfs_bd_prog(const struct lfs_config *c, lfs_block_t block, lfs_off_t off, const void *buffer, lfs_size_t size)
{
    return ow_littlefs_flash_program(c->context, block * c->block_size + off, buffer, size) ? 0 : LFS_ERR_IO;
}

static int ow_lfs_bd_erase(const struct lfs_config *c, lfs_block_t block)
{
    return ow_littlefs_flash_erase(c->context, block * c->block_size, c->block_size) ? 0 : LFS_ERR_IO;
}

static int ow_lfs_bd_sync(const struct lfs_config *c)
{
    return ow_littlefs_flash_sync(c->context) ? 0 : LFS_ERR_IO;
}

static bool ow_lfs_configure(void)
{
    if (ow_lfs_configured)
        return true;
    uint32_t size, erase_size, program_size;
    void *region = ow_littlefs_flash_region(&size, &erase_size, &program_size);
    if (!region || !program_size || !erase_size || size < erase_size)
        return false;
    uint32_t prog_size = program_size > OW_LFS_PROG_SIZE ? program_size : OW_LFS_PROG_SIZE;
    if (prog_size % program_size || OW_LFS_CACHE_SIZE % prog_size || erase_size % OW_LFS_CACHE_SIZE)
        return false;

    ow_lfs_config.context        = region;
    ow_lfs_config.read           = &ow_lfs_bd_read;
    ow_lfs_config.prog           = &ow_lfs_bd_prog;
    ow_lfs_config.erase          = &ow_lfs_bd_erase;
    ow_lfs_config.sync           = &ow_lfs_bd_sync;
    ow_lfs_config.block_size     = erase_size;
    ow_lfs_config.block_count    = size / erase_size;
    ow_lfs_config.read_size      = OW_LFS_READ_SIZE;
    ow_lfs_config.prog_size      = prog_size;
    ow_lfs_config.block_cycles   = OW_LFS_BLOCK_CYCLES;
    ow_lfs_config.cache_size     = OW_LFS_CACHE_SIZE;
    ow_lfs_config.lookahead_size = OW_LFS_LOOKAHEAD_SIZE;
    ow_lfs_config.name_max       = OW_LFS_NAME_MAX;

    ow_lfs_config.read_buffer      = ow_lfs_read_buffer;
    ow_lfs_config.prog_buffer      = ow_lfs_prog_buffer;
    ow_lfs_config.lookahead_buffer = ow_lfs_lookahead_buffer;
    ow_lfs_configured = true;
    return true;
}

static bool ow_lfs_ready(void)
{
    if (ow_lfs_mounted)
        return true;
    if (ow_lfs_mount_state < 0 || !ow_lfs_configure())
        return false;

    int err = lfs_mount(&ow_lfs, &ow_lfs_config);
    if (err != 0)
    {
        ow_lfs_last_error = err;
        ow_lfs_mount_state = -1;
        return false;
    }
    ow_lfs_mounted = true;
    return true;
}

static bool ow_lfs_path(const char *path, size_t path_len, char *buffer, size_t buffer_size)
{
    if (path_len + 1 > buffer_size)
        return false;
    memcpy(buffer, path, path_len);
    buffer[path_len] = 0;
    return true;
}

// littlefs does not create parent directories.
static void ow_lfs_make_parents(char *path)
{
    for (char *p = path + 1; *p; ++p)
    {
        if (*p != '/')
            continue;
        *p = 0;
        lfs_mkdir(&ow_lfs, path);
        *p = '/';
    }
}

// Every failure below records its cause, so a missing path is told apart from a fault.
static int ow_lfs_fail(int err)
{
    ow_lfs_last_error = err;
    return -1;
}

static bool ow_lfs_valid(int h)
{
    return h >= 0 && h < OW_LFS_MAX_FILES && ow_lfs_files[h].used;
}


int ow_littlefs_last_error(void)
{
    return ow_lfs_last_error;
}

int ow_littlefs_info(uint64_t *total, uint64_t *used)
{
    if (!ow_lfs_ready())
        return -1;
    lfs_ssize_t blocks = lfs_fs_size(&ow_lfs);
    if (blocks < 0)
        return -1;
    *total = (uint64_t)ow_lfs_config.block_count * ow_lfs_config.block_size;
    *used = (uint64_t)blocks * ow_lfs_config.block_size;
    return 0;
}

int ow_littlefs_stat(const char *path, size_t path_len, uint64_t *size)
{
    char buffer[OW_LFS_NAME_MAX + 1];
    if (!ow_lfs_ready())
        return -1;
    if (!ow_lfs_path(path, path_len, buffer, sizeof(buffer)))
        return ow_lfs_fail(LFS_ERR_NAMETOOLONG);
    struct lfs_info info;
    int err = lfs_stat(&ow_lfs, buffer[0] ? buffer : "/", &info);
    if (err != 0)
        return ow_lfs_fail(err);
    *size = info.size;
    return 0;
}

int ow_littlefs_unlink(const char *path, size_t path_len)
{
    char buffer[OW_LFS_NAME_MAX + 1];
    if (!ow_lfs_ready())
        return -1;
    if (!ow_lfs_path(path, path_len, buffer, sizeof(buffer)))
        return ow_lfs_fail(LFS_ERR_NAMETOOLONG);
    int err = lfs_remove(&ow_lfs, buffer);
    return err == 0 ? 0 : ow_lfs_fail(err);
}

int ow_littlefs_mkdir(const char *path, size_t path_len)
{
    char buffer[OW_LFS_NAME_MAX + 1];
    if (!ow_lfs_ready() || !ow_lfs_path(path, path_len, buffer, sizeof(buffer)))
        return -1;
    int err = lfs_mkdir(&ow_lfs, buffer);
    return (err == 0 || err == LFS_ERR_EXIST) ? 0 : -1;
}

int ow_littlefs_rename(const char *from, size_t from_len, const char *to, size_t to_len)
{
    char a[OW_LFS_NAME_MAX + 1], b[OW_LFS_NAME_MAX + 1];
    if (!ow_lfs_ready() || !ow_lfs_path(from, from_len, a, sizeof(a)) || !ow_lfs_path(to, to_len, b, sizeof(b)))
        return -1;
    ow_lfs_make_parents(b);
    return lfs_rename(&ow_lfs, a, b) == 0 ? 0 : -1;
}

int ow_littlefs_open(const char *path, size_t path_len, bool write, bool truncate)
{
    char buffer[OW_LFS_NAME_MAX + 1];
    if (!ow_lfs_ready())
        return -1;
    if (!ow_lfs_path(path, path_len, buffer, sizeof(buffer)))
        return ow_lfs_fail(LFS_ERR_NAMETOOLONG);

    int h = 0;
    while (h < OW_LFS_MAX_FILES && ow_lfs_files[h].used)
        ++h;
    if (h == OW_LFS_MAX_FILES)
        return ow_lfs_fail(OW_LFS_ERR_NO_HANDLES);

    int flags = write ? (LFS_O_RDWR | LFS_O_CREAT) : LFS_O_RDONLY;
    if (write && truncate)
        flags |= LFS_O_TRUNC;
    if (write)
        ow_lfs_make_parents(buffer);

    memset(&ow_lfs_files[h].config, 0, sizeof(ow_lfs_files[h].config));
    ow_lfs_files[h].config.buffer = ow_lfs_files[h].buffer;

    int err = lfs_file_opencfg(&ow_lfs, &ow_lfs_files[h].file, buffer, flags, &ow_lfs_files[h].config);
    if (err != 0)
        return ow_lfs_fail(err);
    ow_lfs_files[h].used = true;
    return h;
}

ptrdiff_t ow_littlefs_read(int h, void *buffer, size_t length)
{
    if (!ow_lfs_valid(h))
        return -1;
    lfs_ssize_t n = lfs_file_read(&ow_lfs, &ow_lfs_files[h].file, buffer, length);
    if (n < 0)
        ow_lfs_last_error = n;
    return n;
}

ptrdiff_t ow_littlefs_write(int h, const void *data, size_t length)
{
    if (!ow_lfs_valid(h))
        return -1;
    lfs_ssize_t n = lfs_file_write(&ow_lfs, &ow_lfs_files[h].file, data, length);
    if (n < 0)
        ow_lfs_last_error = n;
    return n;
}

int ow_littlefs_close(int h)
{
    if (!ow_lfs_valid(h))
        return -1;
    int err = lfs_file_close(&ow_lfs, &ow_lfs_files[h].file);
    ow_lfs_files[h].used = false;
    return err == 0 ? 0 : ow_lfs_fail(err);
}

uint64_t ow_littlefs_size(int h)
{
    if (!ow_lfs_valid(h))
        return 0;
    lfs_soff_t n = lfs_file_size(&ow_lfs, &ow_lfs_files[h].file);
    return n < 0 ? 0 : (uint64_t)n;
}

int64_t ow_littlefs_seek(int h, int64_t offset, int whence)
{
    if (!ow_lfs_valid(h))
        return -1;
    int w = whence == 1 ? LFS_SEEK_CUR : (whence == 2 ? LFS_SEEK_END : LFS_SEEK_SET);
    return lfs_file_seek(&ow_lfs, &ow_lfs_files[h].file, (lfs_soff_t)offset, w);
}

int ow_littlefs_truncate(int h, uint64_t length)
{
    if (!ow_lfs_valid(h))
        return -1;
    return lfs_file_truncate(&ow_lfs, &ow_lfs_files[h].file, (lfs_off_t)length) == 0 ? 0 : -1;
}

int ow_littlefs_sync(int h)
{
    if (!ow_lfs_valid(h))
        return -1;
    return lfs_file_sync(&ow_lfs, &ow_lfs_files[h].file) == 0 ? 0 : -1;
}

int ow_littlefs_dir_open(const char *path, size_t path_len)
{
    char buffer[OW_LFS_NAME_MAX + 1];
    if (!ow_lfs_ready())
        return -1;
    if (!ow_lfs_path(path, path_len, buffer, sizeof(buffer)))
        return ow_lfs_fail(LFS_ERR_NAMETOOLONG);

    int h = 0;
    while (h < OW_LFS_MAX_DIRS && ow_lfs_dirs[h].used)
        ++h;
    if (h == OW_LFS_MAX_DIRS)
        return ow_lfs_fail(OW_LFS_ERR_NO_HANDLES);

    int err = lfs_dir_open(&ow_lfs, &ow_lfs_dirs[h].dir, buffer[0] ? buffer : "/");
    if (err != 0)
        return ow_lfs_fail(err);
    ow_lfs_dirs[h].used = true;
    return h;
}

// The name length, 0 at the end of the directory, negative on error.
ptrdiff_t ow_littlefs_dir_read(int h, char *name, size_t name_len, uint64_t *size, int *is_dir)
{
    if (h < 0 || h >= OW_LFS_MAX_DIRS || !ow_lfs_dirs[h].used)
        return -1;

    struct lfs_info info;
    int r = lfs_dir_read(&ow_lfs, &ow_lfs_dirs[h].dir, &info);
    if (r < 0)
    {
        ow_lfs_last_error = r;
        return -1;
    }
    if (r == 0)
        return 0;

    size_t len = strlen(info.name);
    if (len > name_len)
        len = name_len;
    memcpy(name, info.name, len);
    *size = info.size;
    *is_dir = (info.type == LFS_TYPE_DIR);
    return (ptrdiff_t)len;
}

void ow_littlefs_dir_close(int h)
{
    if (h < 0 || h >= OW_LFS_MAX_DIRS || !ow_lfs_dirs[h].used)
        return;
    lfs_dir_close(&ow_lfs, &ow_lfs_dirs[h].dir);
    ow_lfs_dirs[h].used = false;
}

typedef void (*ow_littlefs_format_done)(void *context, int ok);

static int ow_lfs_format(void)
{
    if (!ow_lfs_configure())
        return -1;
    if (ow_lfs_mounted)
    {
        lfs_unmount(&ow_lfs);
        ow_lfs_mounted = false;
    }
    int err = lfs_format(&ow_lfs, &ow_lfs_config);
    if (err == 0)
        ow_lfs_mount_state = 0;
    else
        ow_lfs_last_error = err;
    return err;
}

#ifdef ESP_PLATFORM
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "esp_task_wdt.h"

static ow_littlefs_format_done ow_lfs_done;
static void *ow_lfs_done_context;

static void ow_lfs_format_task(void *argument)
{
    (void)argument;
    esp_task_wdt_add(NULL);
    int err = ow_lfs_format();
    esp_task_wdt_delete(NULL);
    ow_lfs_done(ow_lfs_done_context, err == 0);
    vTaskDelete(NULL);
}

int ow_littlefs_format(ow_littlefs_format_done done, void *context)
{
    ow_lfs_done = done;
    ow_lfs_done_context = context;
    return xTaskCreate(ow_lfs_format_task, "ow-lfs-fmt", 4096, NULL, tskIDLE_PRIORITY + 1, NULL) == pdPASS ? 0 : -1;
}
#else
int ow_littlefs_format(ow_littlefs_format_done done, void *context)
{
    done(context, ow_lfs_format() == 0);
    return 0;
}
#endif

void ow_littlefs_unmount(void)
{
    if (ow_lfs_mounted)
        lfs_unmount(&ow_lfs);
    ow_lfs_mounted = false;
    ow_lfs_configured = false;
    ow_lfs_mount_state = 0;
}
