module driver.fs.yaffs;

version (fs_yaffs):

import urt.fibre : yield, YieldResult;
import urt.log : log_error, log_warning;
import urt.time : get_time, MonoTime, msecs;

import driver.flash : FlashRegion;
version (HapAc2)
    import driver.boards.routerboot : board_volume;
else version (HapAx2)
    import driver.flash.hap_ax2 : board_volume;
else
    import driver.flash.rb760igs : board_volume;
import driver.fs : FileAttributeFlag, FileAttributes, FileBackend, StorageBackend;

nothrow @nogc:

FileBackend yaffs_backend(const(char)[] region)
{
    static foreach (i; 0 .. volume_names.length)
    {
        if (region == volume_names[i])
            return FileBackend(null, &StorageBackend!(Yaffs!i).ops);
    }
    return FileBackend();
}

// Saved configuration is read before system.conf runs, so a volume that holds it must be the built-in root.
FileBackend yaffs_root_backend()
{
    version (HapAx2)
        return yaffs_backend("main");
    else
        return FileBackend();
}

void start_yaffs_slice()
{
    _deadline = get_time() + 2.msecs;
}

private:

__gshared MonoTime _deadline;
__gshared FlashRegion[volume_names.length] _regions;

version (HapAx2)
{
    enum string[2] volume_names = ["boot", "main"];
    enum uint chunk_size = 2048, yaffs_block_size = 128 * 1024;
}
else
{
    enum string[1] volume_names = ["firmware"];
    enum uint chunk_size = 1040, yaffs_block_size = 64 * 1024;
}

struct Yaffs(int volume)
{
static nothrow @nogc:
    enum name = "yaffs";
    enum flat = false;
    enum atomic_rename = true;

    bool missing() => yaffsfs_GetLastError() == -2;
    int last_error() => yaffsfs_GetLastError();

    bool info(out ulong total, out ulong used)
        => mount(volume) && rb_fs_info(volume, &total, &used) == 0;

    bool stat(const(char)[] path, out ulong size)
    {
        FileAttributes info;
        if (!attributes(path, info))
            return false;
        size = info.size;
        return true;
    }

    bool attributes(const(char)[] path, ref FileAttributes info)
    {
        char[1028] name = void;
        auto native = mounted_path(volume, path, name);
        uint flags;
        if (!native || rb_fs_stat(native, &flags, &info.size) != 0)
            return false;
        info.attributes = cast(FileAttributeFlag)flags;
        return true;
    }

    int open(const(char)[] path, bool write, bool truncate)
    {
        char[1028] name = void;
        auto native = mounted_path(volume, path, name);
        return native ? rb_fs_open(native, write, truncate) : -1;
    }

    ptrdiff_t read(int fd, void[] buffer) => rb_fs_read(volume, fd, buffer.ptr, cast(uint)buffer.length);
    ptrdiff_t write(int fd, const(void)[] data) => yaffs_write(fd, data.ptr, cast(uint)data.length);
    bool close(int fd) => yaffs_close(fd) == 0;
    ulong size(int fd) => rb_fs_size(fd);
    long seek(int fd, long offset, int whence)
        => offset < int.min || offset > int.max ? -1 : rb_fs_seek(fd, cast(int)offset, whence);
    bool set_size(int fd, ulong length) => length <= int.max && rb_fs_truncate(fd, cast(uint)length) == 0;
    bool sync(int fd) => rb_fs_sync(volume, fd) == 0;
    bool remove(const(char)[] path) => path_operation!yaffs_unlink(volume, path);
    bool mkdir(const(char)[] path) => path_operation!rb_fs_mkdir(volume, path);
    bool rmdir(const(char)[] path) => path_operation!yaffs_rmdir(volume, path);
    bool rename(const(char)[] from, const(char)[] to) => paths_operation!yaffs_rename(volume, from, to);
    bool hard_link(const(char)[] from, const(char)[] to) => paths_operation!yaffs_link(volume, from, to);

    bool sync_namespace(const(char)[] path)
    {
        FileAttributes info;
        return attributes(path, info) && (info.attributes & FileAttributeFlag.Directory) &&
            rb_fs_sync_namespace(volume) == 0 && _regions[volume].sync();
    }

    int dir_open(const(char)[] path)
    {
        char[1028] name = void;
        auto native = mounted_path(volume, path, name);
        return native ? rb_fs_opendir(volume, native) : -1;
    }

    ptrdiff_t dir_read(int fd, char[] name, out ulong size, out bool is_dir)
    {
        const(char)* entry;
        uint length, flags;
        const result = rb_fs_readdir(fd, &entry, &length, &flags, &size);
        if (result <= 0)
            return result;
        if (length > name.length)
            return -1;
        name[0 .. length] = entry[0 .. length];
        is_dir = (flags & 1) != 0;
        return length;
    }

    void dir_close(int fd) => rb_fs_closedir(fd);
}

bool path_operation(alias operation)(int volume, const(char)[] path)
{
    char[1028] name = void;
    auto native = mounted_path(volume, path, name);
    return native && operation(native) == 0;
}

bool paths_operation(alias operation)(int volume, const(char)[] from, const(char)[] to)
{
    char[1028] source = void, destination = void;
    auto a = mounted_path(volume, from, source);
    auto b = mounted_path(volume, to, destination);
    return a && b && operation(a, b) == 0;
}

bool mount(int volume)
{
    FlashRegion* region = &_regions[volume];
    if (!region.size)
        *region = board_volume(volume_names[volume]);
    immutable read_only = region.program_size == 0;
    return region.size && rb_fs_mount(volume, region.size, yaffs_block_size, chunk_size, read_only, volume == 0) == 0;
}

const(char)* mounted_path(int volume, const(char)[] path, ref char[1028] name)
{
    if (path.length > name.length - 5 || !mount(volume))
        return null;
    name[0 .. 2] = "/v";
    name[2] = cast(char)('0' + volume);
    size_t prefix = 3;
    if (path.length && path[0] != '/')
        name[prefix++] = '/';
    name[prefix .. prefix + path.length] = path[];
    name[prefix + path.length] = '\0';
    return name.ptr;
}

extern(C) int ow_flash_read(int volume, uint offset, ubyte* data, uint count)
{
    if (get_time() >= _deadline && yield() != YieldResult.resumed)
    {
        log_warning("yaffs", "read at ", offset, " refused: the worker is aborting");
        return 0;
    }
    return _regions[volume].read(offset, data[0 .. count]);
}

extern(C) int ow_flash_write(int volume, uint offset, const(ubyte)* data, uint count)
    => _regions[volume].program(offset, data[0 .. count]);

extern(C) int ow_flash_erase(int volume, uint offset, uint count)
    => _regions[volume].erase(offset, count);

extern(C) int ow_flash_is_bad(int volume, uint offset)
    => _regions[volume].is_bad(offset);

extern(C) void ow_yaffs_assert(uint line)
    => log_error("yaffs", "YAFFS assertion at line ", line);

extern(C):
int rb_fs_mount(int volume, uint size, uint block_size, uint chunk_size, int read_only, int boot_volume);
int rb_fs_open(const(char)* path, int write, int truncate);
ulong rb_fs_size(int fd);
int rb_fs_stat(const(char)* path, uint* flags, ulong* size);
int rb_fs_opendir(int volume, const(char)* path);
int rb_fs_readdir(int fd, const(char)** name, uint* length, uint* flags, ulong* size);
void rb_fs_closedir(int fd);
int rb_fs_read(int volume, int fd, void* buffer, uint count);
int yaffs_write(int fd, const(void)* data, uint count);
int rb_fs_seek(int fd, int offset, int whence);
int rb_fs_truncate(int fd, uint length);
int rb_fs_sync(int volume, int fd);
int rb_fs_sync_namespace(int volume);
int rb_fs_info(int volume, ulong* total, ulong* used);
int rb_fs_mkdir(const(char)* path);
int yaffs_unlink(const(char)* path);
int yaffs_rmdir(const(char)* path);
int yaffs_link(const(char)* source, const(char)* destination);
int yaffs_rename(const(char)* source, const(char)* destination);
int yaffs_close(int fd);
int yaffsfs_GetLastError();
