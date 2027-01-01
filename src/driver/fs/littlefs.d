module driver.fs.littlefs;

version (fs_littlefs):

import urt.driver.flash : FlashAttributes, FlashPartition, FlashUse, find_flash_partition;
import driver.flash : FlashRegion, platform_flash_region;
import urt.result : InternalResult, Result;

import manager.fs : FileRequest;

import driver.fs : FileBackend, StorageBackend;

version (Espressif)
    import driver.watchdog : watchdog_feed;
version (AmebaD)
    import driver.watchdog : watchdog_feed;

nothrow @nogc:


FileBackend littlefs_backend(const(char)[] region = null)
{
    if (_active)
        return FileBackend();
    version (Espressif)
        if (!region.length)
            region = "storage";
    bool found = region.length ? find_flash_partition(region, _partition) : find_flash_partition(FlashUse.filesystem, _partition);
    // LittleFS uses raw I/O and can repair or format the selected region.
    if (!found || _partition.use != FlashUse.filesystem ||
        _partition.attributes & (FlashAttributes.encrypted | FlashAttributes.read_only))
        return FileBackend();
    _region = platform_flash_region(_partition);
    return FileBackend(null, &StorageBackend!LittleFs.ops);
}


private:

struct LittleFs
{
static nothrow @nogc:
    enum name = "littlefs";
    enum flat = false;
    enum atomic_rename = true;

    int last_error()
        => ow_littlefs_last_error();

    bool missing()
        => ow_littlefs_last_error() == lfs_err_noent;

    bool info(out ulong total, out ulong used)
        => ow_littlefs_info(&total, &used) == 0;

    bool stat(const(char)[] path, out ulong size)
        => ow_littlefs_stat(path.ptr, path.length, &size) == 0;

    bool remove(const(char)[] path)
        => ow_littlefs_unlink(path.ptr, path.length) == 0;

    bool mkdir(const(char)[] path)
        => ow_littlefs_mkdir(path.ptr, path.length) == 0;

    bool rename(const(char)[] from, const(char)[] to)
        => ow_littlefs_rename(from.ptr, from.length, to.ptr, to.length) == 0;

    int open(const(char)[] path, bool write, bool truncate)
        => ow_littlefs_open(path.ptr, path.length, write, truncate);

    ptrdiff_t read(int fd, void[] buffer)
        => ow_littlefs_read(fd, buffer.ptr, buffer.length);

    ptrdiff_t write(int fd, const(void)[] data)
        => ow_littlefs_write(fd, data.ptr, data.length);

    bool close(int fd)
        => ow_littlefs_close(fd) == 0;

    ulong size(int fd)
        => ow_littlefs_size(fd);

    long seek(int fd, long offset, int whence)
        => ow_littlefs_seek(fd, offset, whence);

    bool set_size(int fd, ulong length)
        => ow_littlefs_truncate(fd, length) == 0;

    bool sync(int fd)
        => ow_littlefs_sync(fd) == 0;

    int dir_open(const(char)[] path)
        => ow_littlefs_dir_open(path.ptr, path.length);

    ptrdiff_t dir_read(int fd, char[] name, out ulong size, out bool is_dir)
    {
        int dir;
        ptrdiff_t r = ow_littlefs_dir_read(fd, name.ptr, name.length, &size, &dir);
        is_dir = dir != 0;
        return r;
    }

    void dir_close(int fd)
        => ow_littlefs_dir_close(fd);

    void format(ref FileRequest request)
    {
        if (ow_littlefs_format(&ow_littlefs_formatted, &request) != 0)
            request.complete(InternalResult.failed);
    }

    bool start()
    {
        _active = true;
        return true;
    }

    void stop()
    {
        ow_littlefs_unmount();
        _active = false;
    }
}

enum lfs_err_noent = -2;

alias FormatDone = extern(C) void function(void*, int) nothrow @nogc;

extern(C) void ow_littlefs_formatted(void* context, int ok)
{
    (cast(FileRequest*)context).complete(ok ? Result.success : InternalResult.failed);
}

__gshared FlashPartition _partition;
__gshared FlashRegion _region;
__gshared bool _active;

extern(C) void* ow_littlefs_flash_region(uint* size, uint* erase_size, uint* program_size)
{
    *size = _region.size;
    *erase_size = _region.erase_size;
    *program_size = _region.program_size;
    return &_region;
}

extern(C) bool ow_littlefs_flash_read(void* context, uint offset, ubyte* buffer, uint size)
{
    version (Espressif)
        watchdog_feed();
    return (cast(FlashRegion*)context).read(offset, buffer[0 .. size]);
}

extern(C) bool ow_littlefs_flash_program(void* context, uint offset, const(ubyte)* data, uint size)
{
    version (Espressif)
        watchdog_feed();
    return progressed((cast(FlashRegion*)context).program(offset, data[0 .. size]));
}

extern(C) bool ow_littlefs_flash_erase(void* context, uint offset, uint size)
{
    version (Espressif)
        watchdog_feed();
    return progressed((cast(FlashRegion*)context).erase(offset, size));
}

// One request can outlast the watchdog in worst-case flash times. Only a completed command feeds it.
bool progressed(bool completed)
{
    version (AmebaD)
    {
        if (completed)
            watchdog_feed();
    }
    return completed;
}

extern(C) bool ow_littlefs_flash_sync(void* context)
    => (cast(FlashRegion*)context).sync();

extern(C)
{
    int ow_littlefs_last_error();
    int ow_littlefs_info(ulong* total, ulong* used);
    int ow_littlefs_stat(const(char)* path, size_t path_len, ulong* size);
    int ow_littlefs_unlink(const(char)* path, size_t path_len);
    int ow_littlefs_mkdir(const(char)* path, size_t path_len);
    int ow_littlefs_rename(const(char)* from, size_t from_len, const(char)* to, size_t to_len);
    int ow_littlefs_open(const(char)* path, size_t path_len, bool write, bool truncate);
    ptrdiff_t ow_littlefs_read(int fd, void* buffer, size_t length);
    ptrdiff_t ow_littlefs_write(int fd, const(void)* data, size_t length);
    int ow_littlefs_close(int fd);
    ulong ow_littlefs_size(int fd);
    long ow_littlefs_seek(int fd, long offset, int whence);
    int ow_littlefs_truncate(int fd, ulong length);
    int ow_littlefs_sync(int fd);
    int ow_littlefs_dir_open(const(char)* path, size_t path_len);
    ptrdiff_t ow_littlefs_dir_read(int fd, char* name, size_t name_len, ulong* size, int* is_dir);
    void ow_littlefs_dir_close(int fd);
    int ow_littlefs_format(FormatDone done, void* context);
    void ow_littlefs_unmount();
}


unittest
{
    import urt.driver.flash : set_ram_flash;
    import manager.fs : mount_filesystem, report_backend_stack, unmount_filesystem;
    import driver.fs : stack_workload;

    static __gshared ubyte[64 * 1024] image;

    set_ram_flash(image[], 4096);
    scope (exit) set_ram_flash(null, 0);
    {
        import manager.fs;

        FileRequest request;
        bool run(scope void delegate(ref FileRequest) nothrow @nogc submit)
            => !!run_file_request(request, submit);

        File file;
        Directory dir;
        DirEntry entry;
        FileAttributes attributes;
        FileVolumeInfo info;
        char[16] buffer;

        assert(!mount_filesystem("/", "littlefs", "missing"));
        assert(!mount_filesystem("/", "littlefs", "ram", "/"));
        assert(mount_filesystem("/", "littlefs", "ram"));
        assert(!mount_filesystem("other/", "littlefs", "ram"));
        assert(!run((ref r) => get_file_attributes(r, "x", attributes)));
        assert(run((ref r) => format_filesystem(r, "/")));

        assert(run((ref r) => open(r, file, "dir/a.txt", FileOpenMode.WriteTruncate)));
        assert(run((ref r) => write(r, file, "hello")) && request.bytes == 5);
        FileRequest probe;
        assert(run_file_request(probe, (ref r) => format_filesystem(r, "")) == file_busy);
        assert(run((ref r) => close(r, file)));
        assert(run((ref r) => get_file_attributes(r, "/dir/a.txt", attributes)) && attributes.size == 5);

        assert(run((ref r) => open(r, file, "dir/a.txt", FileOpenMode.WriteAppend)));
        assert(run((ref r) => write(r, file, " world")));
        assert(run((ref r) => close(r, file)));
        assert(run((ref r) => rename_file(r, "dir/a.txt", "dir/b.txt")));

        assert(run((ref r) => open(r, dir, "dir")));
        assert(run((ref r) => read(r, dir, entry)) && !request.at_end && entry.name == "b.txt" && entry.size == 11 && !entry.is_directory);
        assert(run((ref r) => read(r, dir, entry)) && request.at_end);
        assert(run((ref r) => close(r, dir)));
        assert(run((ref r) => open(r, dir, "")));
        assert(run((ref r) => read(r, dir, entry)) && entry.name == "dir" && entry.is_directory);
        assert(run((ref r) => close(r, dir)));

        assert(run((ref r) => get_volume_info(r, "/", info)) && info.name == "littlefs" && info.total == image.length && info.used && info.open_handles == 0);

        assert(unmount_filesystem("/") && mount_filesystem("", "littlefs", "ram"));
        assert(run((ref r) => open(r, file, "dir/b.txt", FileOpenMode.ReadExisting)));
        assert(run((ref r) => read_at(r, file, buffer[], 6)) && buffer[0 .. request.bytes] == "world");
        assert(run((ref r) => read(r, file, buffer[])) && buffer[0 .. request.bytes] == "hello world");
        assert(run((ref r) => close(r, file)));
        assert(run((ref r) => delete_file(r, "dir/b.txt")));
        assert(!run((ref r) => open(r, file, "dir/b.txt", FileOpenMode.ReadExisting)) && !file.is_open());
        assert(unmount_filesystem("/"));
    }

    report_backend_stack("littlefs");
    assert(mount_filesystem("conf/", "littlefs", "ram"));
    stack_workload("littlefs over RAM flash");
    assert(unmount_filesystem("conf"));
}
