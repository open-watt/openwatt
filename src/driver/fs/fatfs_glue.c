#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#include "ff.h"

#define FILE_SLOTS 8
#define DIR_SLOTS  2
#define INVALID_HANDLE (-1)

struct open_file
{
    FIL file;
    FSIZE_t position;
    bool used;
    bool writable;
};

static FATFS volume;
static struct open_file files[FILE_SLOTS];
static struct
{
    DIR dir;
    bool used;
} dirs[DIR_SLOTS];
static FRESULT last_error;

static bool checked(FRESULT result)
{
    last_error = result;
    return result == FR_OK;
}

static void make_path(char *target, const char *path, size_t length)
{
    target[0] = '/';
    if (length)
        memcpy(target + 1, path, length);
    target[length + 1] = '\0';
}

void ow_fatfs_mount(void)
{
    f_mount(&volume, "", 0);
}

void ow_fatfs_unmount(void)
{
    f_mount(NULL, "", 0);
    memset(files, 0, sizeof(files));
    memset(dirs, 0, sizeof(dirs));
}

bool ow_fatfs_missing(void)
{
    return last_error == FR_NO_FILE || last_error == FR_NO_PATH;
}

int ow_fatfs_last_error(void)
{
    return last_error;
}

bool ow_fatfs_info(uint64_t *total, uint64_t *used)
{
    DWORD free_clusters;
    FATFS *fs;
    if (!checked(f_getfree("", &free_clusters, &fs)))
        return false;
    uint64_t cluster_size = (uint64_t)fs->csize * FF_MIN_SS;
    DWORD clusters = fs->n_fatent - 2;
    *total = clusters * cluster_size;
    *used = *total - free_clusters * cluster_size;
    return true;
}

bool ow_fatfs_format(void *work, uint32_t length)
{
    const MKFS_PARM options = { .fmt = FM_ANY | FM_SFD };
    return checked(f_mkfs("", &options, work, length));
}

bool ow_fatfs_stat(const char *path, size_t length, uint64_t *size)
{
    char name[1025];
    FILINFO info;
    make_path(name, path, length);
    if (!checked(f_stat(name, &info)))
        return false;
    *size = info.fsize;
    return true;
}

bool ow_fatfs_remove(const char *path, size_t length)
{
    char name[1025];
    make_path(name, path, length);
    return checked(f_unlink(name));
}

bool ow_fatfs_mkdir(const char *path, size_t length)
{
    char name[1025];
    make_path(name, path, length);
    FRESULT result = f_mkdir(name);
    return checked(result == FR_EXIST ? FR_OK : result);
}

int ow_fatfs_open(const char *path, size_t length, bool write, bool truncate)
{
    for (int i = 0; i < FILE_SLOTS; ++i)
    {
        struct open_file *slot = &files[i];
        if (slot->used)
            continue;
        char name[1025];
        make_path(name, path, length);
        BYTE mode = write ? FA_READ | FA_WRITE | (truncate ? FA_CREATE_ALWAYS : FA_OPEN_ALWAYS) : FA_READ;
        if (!checked(f_open(&slot->file, name, mode)))
            return INVALID_HANDLE;
        slot->position = 0;
        slot->writable = write;
        slot->used = true;
        return i;
    }
    checked(FR_TOO_MANY_OPEN_FILES);
    return INVALID_HANDLE;
}

bool ow_fatfs_close(int handle)
{
    struct open_file *slot = &files[handle];
    // The caller's handle is gone whatever happens; a removed card fails here every time.
    slot->used = false;
    if (checked(f_close(&slot->file)))
        return true;
    // FatFs keeps the file locked when its last flush fails, unless there is nothing to flush.
    slot->file.flag = 0;
    f_close(&slot->file);
    return false;
}

static bool seek_file(FIL *file, FSIZE_t position)
{
    return checked(f_lseek(file, position)) && f_tell(file) == position;
}

static bool extend_file(FIL *file, FSIZE_t size)
{
    static const BYTE zero[FF_MIN_SS];
    if (!seek_file(file, f_size(file)))
        return false;
    while (f_tell(file) < size)
    {
        FSIZE_t left = size - f_tell(file);
        UINT chunk = left < sizeof(zero) ? left : sizeof(zero);
        UINT written;
        if (!checked(f_write(file, zero, chunk, &written)) || written != chunk)
            return false;
    }
    return true;
}

ptrdiff_t ow_fatfs_read(int handle, void *data, size_t length)
{
    struct open_file *slot = &files[handle];
    if (slot->position >= f_size(&slot->file))
        return 0;
    UINT bytes;
    if (!seek_file(&slot->file, slot->position) ||
        !checked(f_read(&slot->file, data, length > UINT32_MAX ? UINT32_MAX : length, &bytes)))
        return -1;
    slot->position += bytes;
    return bytes;
}

ptrdiff_t ow_fatfs_write(int handle, const void *data, size_t length)
{
    struct open_file *slot = &files[handle];
    if (!length)
        return 0;
    if (!slot->writable || length > UINT32_MAX - slot->position)
        return -1;
    FIL *file = &slot->file;
    if (slot->position > f_size(file) ? !extend_file(file, slot->position) : !seek_file(file, slot->position))
        return -1;
    UINT bytes;
    if (!checked(f_write(file, data, length, &bytes)))
        return -1;
    slot->position += bytes;
    return bytes;
}

uint64_t ow_fatfs_size(int handle)
{
    return f_size(&files[handle].file);
}

int64_t ow_fatfs_seek(int handle, int64_t offset, int whence)
{
    struct open_file *slot = &files[handle];
    int64_t base = whence == 0 ? 0 : whence == 1 ? slot->position : f_size(&slot->file);
    if (offset < -base || offset > UINT32_MAX - base)
        return -1;
    slot->position = base + offset;
    return slot->position;
}

bool ow_fatfs_truncate(int handle, uint64_t length)
{
    struct open_file *slot = &files[handle];
    if (!slot->writable || length > UINT32_MAX)
        return false;
    FIL *file = &slot->file;
    if (length > f_size(file))
        return extend_file(file, length);
    return seek_file(file, length) && checked(f_truncate(file));
}

bool ow_fatfs_sync(int handle)
{
    return checked(f_sync(&files[handle].file));
}

int ow_fatfs_dir_open(const char *path, size_t length)
{
    for (int i = 0; i < DIR_SLOTS; ++i)
    {
        if (dirs[i].used)
            continue;
        char name[1025];
        make_path(name, path, length);
        if (!checked(f_opendir(&dirs[i].dir, name)))
            return INVALID_HANDLE;
        dirs[i].used = true;
        return i;
    }
    checked(FR_TOO_MANY_OPEN_FILES);
    return INVALID_HANDLE;
}

ptrdiff_t ow_fatfs_dir_read(int handle, char *name, size_t capacity, uint64_t *size, bool *directory)
{
    FILINFO info;
    if (!checked(f_readdir(&dirs[handle].dir, &info)))
        return -1;
    size_t length = strlen(info.fname);
    if (length > capacity)
        return -1;
    memcpy(name, info.fname, length);
    *size = info.fsize;
    *directory = (info.fattrib & AM_DIR) != 0;
    return length;
}

void ow_fatfs_dir_close(int handle)
{
    checked(f_closedir(&dirs[handle].dir));
    dirs[handle].used = false;
}
