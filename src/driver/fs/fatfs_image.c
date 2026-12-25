#define _FILE_OFFSET_BITS 64

#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#include "ff.h"

static int image = -1;
static uint32_t sectors;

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

uint32_t ow_fatfs_image_sectors(void)
{
    return sectors;
}

bool ow_fatfs_image_read(uint32_t sector, void *data, size_t length)
{
    off_t offset = (off_t)sector * FF_MIN_SS;
    for (size_t done = 0; done < length;)
    {
        ssize_t step = pread(image, (char *)data + done, length - done, offset + done);
        if (step <= 0 && !(step < 0 && errno == EINTR))
            return false;
        done += step > 0 ? step : 0;
    }
    return true;
}

bool ow_fatfs_image_write(uint32_t sector, const void *data, size_t length)
{
    off_t offset = (off_t)sector * FF_MIN_SS;
    for (size_t done = 0; done < length;)
    {
        ssize_t step = pwrite(image, (const char *)data + done, length - done, offset + done);
        if (step <= 0 && !(step < 0 && errno == EINTR))
            return false;
        done += step > 0 ? step : 0;
    }
    return true;
}

bool ow_fatfs_image_sync(void)
{
    return fsync(image) == 0;
}
