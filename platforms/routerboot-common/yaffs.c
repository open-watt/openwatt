/* YAFFS Direct adapter for the RouterBOARD flash volumes. */
#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "yportenv.h"
#include "yaffs_guts.h"
#include "yaffs_cache.h"
#include "yaffsfs.h"
#include "yaffs_packedtags2.h"

enum { max_volumes = 2 };

extern int ow_flash_read(int volume, uint32_t offset, uint8_t *data, uint32_t count);
extern int ow_flash_write(int volume, uint32_t offset, const uint8_t *data, uint32_t count);
extern int ow_flash_erase(int volume, uint32_t offset, uint32_t count);
extern int ow_flash_is_bad(int volume, uint32_t offset);
extern void ow_yaffs_assert(uint32_t line);

enum { BLOCK_ERASED = 1, BLOCK_UNREADABLE = 2 };

struct volume
{
    struct yaffs_dev dev;
    uint32_t block_size, chunk_size, chunks_per_block;
    int block_count;
    int registered, mounted;
    /* The last chunk whose tags read blank. */
    int blank_chunk;
    /* One byte of BLOCK_ flags per block, for this mount. */
    uint8_t *blocks;
    /* A write or erase failed since the last sync. YAFFS does not report every one to its caller. */
    int media_error;
};

static struct volume volumes[max_volumes];
static const char *const mount_paths[max_volumes] = { "/v0", "/v1" };
static int fs_error;

unsigned yaffs_trace_mask;

int ow_yaffs_printf(const char *format, ...)
{
    (void)format;
    return 0;
}

int ow_yaffs_puts(const char *text)
{
    (void)text;
    return 0;
}

void yaffsfs_Lock(void) {}
void yaffsfs_Unlock(void) {}
u32 yaffsfs_CurrentTime(void) { return 0; }
void yaffsfs_SetError(int err) { fs_error = err; }
int yaffsfs_GetLastError(void) { return fs_error; }
void *yaffsfs_malloc(size_t size) { return malloc(size); }
void yaffsfs_free(void *ptr) { free(ptr); }
int yaffsfs_CheckMemRegion(const void *address, size_t size, int writing)
{
    (void)size;
    (void)writing;
    return address ? 0 : -1;
}
void yaffs_bug_fn(const char *file_name, int line_no)
{
    (void)file_name;
    ow_yaffs_assert(line_no);
    abort();
}

static struct volume *volume_of(struct yaffs_dev *dev)
{
    return dev->driver_context;
}

static int volume_index(const struct volume *volume)
{
    return (int)(volume - volumes);
}

static int valid_block(const struct volume *volume, int block)
{
    return block >= 0 && block < volume->block_count;
}

static int block_of(const struct volume *volume, int chunk)
{
    return chunk / (int)volume->chunks_per_block;
}

static int is_first_in_block(const struct volume *volume, int chunk)
{
    return chunk % (int)volume->chunks_per_block == 0;
}

static int check_bad(struct yaffs_dev *dev, int block)
{
    struct volume *volume = volume_of(dev);
    return valid_block(volume, block) &&
        !ow_flash_is_bad(volume_index(volume), (uint32_t)block * volume->block_size) ? YAFFS_OK : YAFFS_FAIL;
}

static int mark_bad(struct yaffs_dev *dev, int block)
{
    (void)dev;
    (void)block;
    return YAFFS_FAIL;
}

static int erase_block(struct yaffs_dev *dev, int block)
{
    struct volume *volume = volume_of(dev);
    /* YAFFS erases dirty blocks while scanning, even for a read-only mount. */
    if (dev->read_only || !valid_block(volume, block))
        return YAFFS_FAIL;
    /* Garbage collection drops a page it cannot read, then erases the block. Refusing keeps the only copy of that page
     * for the next mount to find. */
    if (!(volume->blocks[block] & BLOCK_UNREADABLE) &&
        ow_flash_erase(volume_index(volume), (uint32_t)block * volume->block_size, volume->block_size))
    {
        volume->blocks[block] |= BLOCK_ERASED;
        return YAFFS_OK;
    }
    volume->media_error = 1;
    return YAFFS_FAIL;
}

static int valid_chunk(const struct volume *volume, int chunk, int count, int oob_count)
{
    return chunk >= 0 && valid_block(volume, block_of(volume, chunk)) &&
        count == (int)volume->chunk_size && oob_count == 0;
}

static uint32_t chunk_offset(const struct volume *volume, uint32_t chunk)
{
    return chunk / volume->chunks_per_block * volume->block_size +
        chunk % volume->chunks_per_block * volume->chunk_size;
}

/* A failure can be passing, and YAFFS would treat it as lost data. */
static int read_flash(struct volume *volume, uint32_t offset, u8 *data, uint32_t count)
{
    for (int tries = 0; tries < 3; ++tries)
        if (ow_flash_read(volume_index(volume), offset, data, count))
            return 1;
    return 0;
}

static int read_chunk(struct yaffs_dev *dev, int chunk, u8 *data, int count,
    u8 *oob, int oob_count, enum yaffs_ecc_result *ecc)
{
    struct volume *volume = volume_of(dev);
    (void)oob;
    if (!valid_chunk(volume, chunk, count, oob_count) ||
        !read_flash(volume, chunk_offset(volume, chunk), data, count))
    {
        /* YAFFS ignores the tags of a failed read and uses stale ones, so report an unreadable blank page instead. */
        memset(data, 0xff, count);
        *ecc = YAFFS_ECC_RESULT_UNFIXED;
        return YAFFS_OK;
    }
    *ecc = YAFFS_ECC_RESULT_NO_ERROR;
    return YAFFS_OK;
}

/* A scan needs only the tags at the end of each chunk, except in the last chunk written to a block. Power can fail
 * while that one is written, so it is read in full. */
static int read_tags(struct yaffs_dev *dev, int chunk, u8 *data, struct yaffs_ext_tags *tags)
{
    struct volume *volume = volume_of(dev);
    struct yaffs_packed_tags2_tags_only packed;
    enum yaffs_ecc_result ecc = YAFFS_ECC_RESULT_NO_ERROR;
    const int last_written = chunk + 1 == volume->blank_chunk || is_first_in_block(volume, chunk + 1);
    int result = YAFFS_OK;
    if (data || last_written)
    {
        u8 *buffer = data ? data : yaffs_get_temp_buffer(dev);
        result = read_chunk(dev, chunk, buffer, (int)volume->chunk_size, NULL, 0, &ecc);
        memcpy(&packed, buffer + dev->data_bytes_per_chunk, sizeof(packed));
        /* Only a page in use is read for its data. The scan also finds pages that a power cut left unreadable. */
        if (data && ecc == YAFFS_ECC_RESULT_UNFIXED && valid_block(volume, block_of(volume, chunk)))
            volume->blocks[block_of(volume, chunk)] |= BLOCK_UNREADABLE;
        if (!data)
            yaffs_release_temp_buffer(dev, buffer);
    }
    else if (!valid_chunk(volume, chunk, (int)volume->chunk_size, 0) ||
        !read_flash(volume, chunk_offset(volume, chunk) + dev->data_bytes_per_chunk, (u8 *)&packed, sizeof(packed)))
    {
        memset(&packed, 0xff, sizeof(packed));
        ecc = YAFFS_ECC_RESULT_UNFIXED;
    }
    /* NOR has no ECC to show that power failed while the tags were being written. YAFFS would read a blank ID as flags. */
    if (packed.seq_number != 0xffffffff && packed.chunk_id == 0xffffffff)
        ecc = YAFFS_ECC_RESULT_UNFIXED;
    if (ecc == YAFFS_ECC_RESULT_UNFIXED)
        ++dev->n_ecc_unfixed;
    if (tags)
    {
        yaffs_unpack_tags2_tags_only(dev, tags, &packed);
        if (ecc == YAFFS_ECC_RESULT_UNFIXED)
            tags->ecc_result = ecc;
        else if (!tags->chunk_used)
            volume->blank_chunk = chunk;
    }
    return ecc == YAFFS_ECC_RESULT_UNFIXED ? YAFFS_FAIL : result;
}

/* YAFFS judges a block by its first page alone, which would discard the rest of a block whose first page has failed. */
static int query_block(struct yaffs_dev *dev, int block, enum yaffs_block_state *state, u32 *seq_number)
{
    const struct volume *volume = volume_of(dev);
    *seq_number = 0;
    if (check_bad(dev, block) != YAFFS_OK)
    {
        *state = YAFFS_BLOCK_STATE_DEAD;
        return YAFFS_FAIL;
    }
    *state = YAFFS_BLOCK_STATE_EMPTY;
    for (uint32_t i = 0; i < volume->chunks_per_block; ++i)
    {
        struct yaffs_ext_tags tags;
        memset(&tags, 0, sizeof(tags));
        dev->tagger.read_chunk_tags_fn(dev, block * (int)volume->chunks_per_block + (int)i, NULL, &tags);
        if (tags.chunk_used)
        {
            *seq_number = tags.seq_number;
            *state = YAFFS_BLOCK_STATE_NEEDS_SCAN;
            break;
        }
        if (tags.ecc_result != YAFFS_ECC_RESULT_UNFIXED)
            break;
    }
    return YAFFS_OK;
}

static int write_chunk(struct yaffs_dev *dev, int chunk, const u8 *data, int count,
    const u8 *oob, int oob_count)
{
    struct volume *volume = volume_of(dev);
    (void)oob;
    if (dev->read_only || !valid_chunk(volume, chunk, count, oob_count))
        return YAFFS_FAIL;
    /* An interrupted erase can leave a block that only starts erased, so one found empty is erased again before use. */
    const int block = block_of(volume, chunk);
    if (is_first_in_block(volume, chunk) && !(volume->blocks[block] & BLOCK_ERASED) && erase_block(dev, block) != YAFFS_OK)
        return YAFFS_FAIL;
    if (ow_flash_write(volume_index(volume), chunk_offset(volume, chunk), data, count))
        return YAFFS_OK;
    volume->media_error = 1;
    return YAFFS_FAIL;
}

static int mount_volume(int index, int read_only)
{
    struct volume *volume = &volumes[index];
    struct yaffs_param *param = &volume->dev.param;
    struct yaffs_driver *drv = &volume->dev.drv;
    if (volume->mounted)
        return -1;
    if (!volume->registered)
    {
        volume->dev.driver_context = volume;
        param->name = mount_paths[index];
        param->start_block = 0;
        param->end_block = volume->block_count - 1;
        param->n_reserved_blocks = 2;
        /* Without a cache, every write that ends inside a chunk programs that chunk again. */
        param->n_caches = 10;
        param->total_bytes_per_chunk = volume->chunk_size;
        param->chunks_per_block = volume->chunks_per_block;
        param->is_yaffs2 = 1;
        param->inband_tags = 1;
        param->no_tags_ecc = 1;
        param->skip_checkpt_rd = 1;
        param->skip_checkpt_wr = 1;
        param->disable_summary = 1;
        param->stored_endian = 1;
        drv->drv_check_bad_fn = check_bad;
        drv->drv_mark_bad_fn = mark_bad;
        drv->drv_erase_fn = erase_block;
        drv->drv_read_chunk_fn = read_chunk;
        drv->drv_write_chunk_fn = write_chunk;
        volume->dev.tagger.query_block_fn = query_block;
        volume->dev.tagger.read_chunk_tags_fn = read_tags;
        yaffs_add_device(&volume->dev);
        volume->registered = 1;
    }
    if (!volume->blocks && !(volume->blocks = malloc(volume->block_count)))
        return -1;
    memset(volume->blocks, 0, volume->block_count);
    volume->blank_chunk = -1;
    if (yaffs_mount2(mount_paths[index], read_only) != 0)
        return -1;
    volume->mounted = 1;
    return 0;
}

/* Mounting for writing erases what YAFFS does not recognise, so the boot volume must first show its boot file. */
static int has_boot_file(int index)
{
    static const char *const names[] = { "/bootimage", "/bootimage.original", "/kernel", "/kernel.original" };
    for (unsigned i = 0; i < sizeof(names) / sizeof(names[0]); ++i)
    {
        char path[32];
        struct yaffs_stat st;
        strcpy(path, mount_paths[index]);
        strcat(path, names[i]);
        if (yaffs_lstat(path, &st) == 0)
            return 1;
    }
    return 0;
}

/* A volume without a boot file may be written if it is blank or its first used block carries YAFFS tags. Unreadable
 * flash is not blank. */
static int has_yaffs(int index)
{
    const struct volume *volume = &volumes[index];
    int unreadable = 0;
    for (int block = 0; block < volume->block_count; ++block)
    {
        const uint32_t offset = (uint32_t)block * volume->block_size;
        struct yaffs_packed_tags2_tags_only tags;
        if (ow_flash_is_bad(index, offset))
            continue;
        if (!ow_flash_read(index, offset + volume->chunk_size - sizeof(tags), (uint8_t *)&tags, sizeof(tags)))
        {
            unreadable = 1;
            continue;
        }
        if (tags.seq_number == 0xffffffff || tags.seq_number == YAFFS_SEQUENCE_BAD_BLOCK)
            continue;
        return tags.seq_number == YAFFS_SEQUENCE_CHECKPOINT_DATA ||
            (tags.seq_number >= YAFFS_LOWEST_SEQUENCE_NUMBER && tags.seq_number < YAFFS_HIGHEST_SEQUENCE_NUMBER);
    }
    return !unreadable;
}

int rb_fs_mount(int index, uint32_t size, uint32_t block_size, uint32_t chunk_size, int read_only, int boot_volume)
{
    if (index < 0 || index >= max_volumes)
        return -1;
    struct volume *volume = &volumes[index];
    if (volume->mounted)
        return 0;
    if (volume->registered || size == 0 || block_size == 0 || size % block_size ||
        chunk_size == 0 || chunk_size > block_size)
        return -1;
    volume->block_size = block_size;
    volume->chunk_size = chunk_size;
    volume->chunks_per_block = block_size / chunk_size;
    volume->block_count = size / block_size;
    if (!read_only && !boot_volume)
        return has_yaffs(index) ? mount_volume(index, 0) : -1;
    if (mount_volume(index, 1) != 0)
        return -1;
    if (read_only)
        return 0;

    int valid = has_boot_file(index);
    if (yaffs_unmount(mount_paths[index]) != 0)
        valid = 0;
    volume->mounted = 0;
    return valid ? mount_volume(index, 0) : -1;
}

/* As on littlefs, writing a file creates its missing parents. */
static int make_parents(const char *path)
{
    char parent[1028];
    int made = 0;
    if (strlen(path) >= sizeof(parent))
        return 0;
    strcpy(parent, path);
    for (char *at = strchr(parent + 1, '/'); at && (at = strchr(at + 1, '/')) != NULL;)
    {
        *at = '\0';
        made |= yaffs_mkdir(parent, 0700) == 0;
        *at = '/';
    }
    return made;
}

int rb_fs_open(const char *path, int write, int truncate)
{
    const int flags = write ? O_RDWR | O_CREAT | (truncate ? O_TRUNC : 0) : O_RDONLY;
    int fd = yaffs_open(path, flags, 0600);
    if (fd < 0 && write && fs_error == -ENOENT && make_parents(path))
        fd = yaffs_open(path, flags, 0600);
    return fd;
}

uint64_t rb_fs_size(int fd)
{
    struct yaffs_stat st;
    return yaffs_fstat(fd, &st) == 0 ? st.st_size : 0;
}

/* YAFFS returns the contents of a page it could not read as if they were good. */
int rb_fs_read(int index, int fd, void *buffer, uint32_t count)
{
    struct yaffs_dev *dev = &volumes[index].dev;
    const u32 unfixed = dev->n_ecc_unfixed;
    const int result = yaffs_read(fd, buffer, count);
    if (dev->n_ecc_unfixed == unfixed)
        return result;
    /* The bad contents may be cached, where the next read would find them. */
    struct yaffs_stat st;
    struct yaffs_obj *object = yaffs_fstat(fd, &st) == 0 ? yaffs_find_by_number(dev, st.st_ino) : NULL;
    if (object)
        yaffs_flush_file_cache(object, 1);
    fs_error = -EIO;
    return -1;
}

int rb_fs_seek(int fd, int offset, int whence)
{
    return yaffs_lseek(fd, offset, whence);
}

int rb_fs_truncate(int fd, uint32_t size)
{
    return yaffs_ftruncate(fd, size);
}

int rb_fs_mkdir(const char *path)
{
    return yaffs_mkdir(path, 0700);
}

/* Reports each failure once, so that a retry can succeed after YAFFS has moved to another block. */
static int take_media_error(int index)
{
    const int failed = volumes[index].media_error;
    volumes[index].media_error = 0;
    return failed;
}

int rb_fs_sync(int index, int fd)
{
    const int result = yaffs_fsync(fd);
    return take_media_error(index) ? -1 : result;
}

int rb_fs_sync_namespace(int index)
{
    const int result = yaffs_sync_files(mount_paths[index]);
    return take_media_error(index) ? -1 : result;
}

int rb_fs_info(int index, uint64_t *total, uint64_t *used)
{
    const Y_LOFF_T capacity = yaffs_totalspace(mount_paths[index]);
    const Y_LOFF_T free_bytes = yaffs_freespace(mount_paths[index]);
    if (capacity < 0 || free_bytes < 0 || free_bytes > capacity)
        return -1;
    *total = capacity;
    *used = capacity - free_bytes;
    return 0;
}

int rb_fs_stat(const char *path, uint32_t *flags, uint64_t *size)
{
    struct yaffs_stat st;
    int result = yaffs_lstat(path, &st);
    if (!result)
    {
        *flags = (S_ISDIR(st.st_mode) ? 1 : S_ISLNK(st.st_mode) ? 8 : 0) |
            (!(st.st_mode & 0222) ? 4 : 0);
        *size = st.st_size;
    }
    return result;
}

static yaffs_DIR *directories[8];
static struct volume *directory_volumes[8];

int rb_fs_opendir(int index, const char *path)
{
    for (unsigned i = 0; i < sizeof(directories) / sizeof(directories[0]); ++i)
    {
        if (!directories[i])
        {
            directories[i] = yaffs_opendir(path);
            directory_volumes[i] = &volumes[index];
            return directories[i] ? (int)i : -1;
        }
    }
    fs_error = -EMFILE;
    return -1;
}

int rb_fs_readdir(int fd, const char **name, uint32_t *length, uint32_t *flags,
    uint64_t *size)
{
    fs_error = 0;
    struct yaffs_dirent *entry = yaffs_readdir(directories[fd]);
    if (!entry)
        return fs_error ? -1 : 0;
    *name = entry->d_name;
    *length = strlen(entry->d_name);
    /* YAFFS Direct leaves d_type unset. d_ino identifies the actual object. */
    struct yaffs_obj *object = yaffs_find_by_number(&directory_volumes[fd]->dev, entry->d_ino);
    if (!object)
        return -1;
    unsigned type = yaffs_get_obj_type(object);
    *flags = (type == DT_DIR ? 1 : type == DT_LNK ? 8 : 0) |
        (entry->d_name[0] == '.' ? 2 : 0);
    *size = yaffs_get_obj_length(object);
    return 1;
}

void rb_fs_closedir(int fd)
{
    yaffs_closedir(directories[fd]);
    directories[fd] = NULL;
}
