#define _FILE_OFFSET_BITS 64

#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#include "ff.h"
#include "diskio.h"

static int image = -1;
static LBA_t sectors;

bool ow_fatfs_open_image(const char *path)
{
    int fd = open(path, O_RDWR | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0)
        return false;
    struct stat st;
    if (flock(fd, LOCK_EX | LOCK_NB) || fstat(fd, &st) || !S_ISREG(st.st_mode) ||
        st.st_size < 64 * FF_MIN_SS || st.st_size % FF_MIN_SS ||
        (uint64_t)st.st_size / FF_MIN_SS > UINT32_MAX)
    {
        close(fd);
        return false;
    }
    image = fd;
    sectors = st.st_size / FF_MIN_SS;
    return true;
}

void ow_fatfs_close_image(void)
{
    close(image);
    image = -1;
    sectors = 0;
}

DSTATUS disk_status(BYTE drive)
{
    return drive == 0 && image >= 0 ? 0 : STA_NOINIT | STA_NODISK;
}

DSTATUS disk_initialize(BYTE drive)
{
    return disk_status(drive);
}

static DRESULT transfer(BYTE drive, void *read_buffer, const void *write_buffer, LBA_t sector, UINT count)
{
    if (disk_status(drive))
        return RES_NOTRDY;
    if (!count || sector >= sectors || count > sectors - sector || count > SIZE_MAX / FF_MIN_SS)
        return RES_PARERR;

    off_t offset = (off_t)sector * FF_MIN_SS;
    size_t left = (size_t)count * FF_MIN_SS;
    size_t done = 0;
    while (left)
    {
        ssize_t step = write_buffer
            ? pwrite(image, (const BYTE *)write_buffer + done, left, offset)
            : pread(image, (BYTE *)read_buffer + done, left, offset);
        if (step < 0 && errno == EINTR)
            continue;
        if (step <= 0)
            return RES_ERROR;
        left -= step;
        done += step;
        offset += step;
    }
    return RES_OK;
}

DRESULT disk_read(BYTE drive, BYTE *buffer, LBA_t sector, UINT count)
{
    return transfer(drive, buffer, NULL, sector, count);
}

DRESULT disk_write(BYTE drive, const BYTE *buffer, LBA_t sector, UINT count)
{
    return transfer(drive, NULL, buffer, sector, count);
}

DRESULT disk_ioctl(BYTE drive, BYTE command, void *buffer)
{
    if (disk_status(drive))
        return RES_NOTRDY;
    switch (command)
    {
        case CTRL_SYNC:
            return fsync(image) ? RES_ERROR : RES_OK;
        case GET_SECTOR_COUNT:
            *(LBA_t *)buffer = sectors;
            return RES_OK;
        case GET_BLOCK_SIZE:
            *(DWORD *)buffer = 1;
            return RES_OK;
        default:
            return RES_PARERR;
    }
}
