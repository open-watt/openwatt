module driver.fs.fatfs;

version (fs_fatfs):

import urt.result : InternalResult, Result;

import manager.fs : FileRequest;
import driver.fs : FileBackend, FileBackendOps, StorageBackend;
import driver.fs.file_worker : acquire_file_worker, release_file_worker, submit_file_job;

version (fs_fatfs_sdmmc) {} else
{
    import urt.mem.temp : tconcat;
    import urt.string : String, make_string;
}

nothrow @nogc:


version (fs_fatfs_sdmmc)
{
    FileBackend fatfs_backend()
        => _mounted ? FileBackend() : FileBackend(null, &ops);
}
else
{
    FileBackend fatfs_backend(const(char)[] path)
    {
        if (_mounted || !path.length)
            return FileBackend();
        foreach (char ch; path)
            if (ch == '\0')
                return FileBackend();
        _image = path.make_string();
        return FileBackend(null, &ops);
    }
}

private:

version (fs_fatfs_sdmmc) {} else
    __gshared String _image;
__gshared bool _mounted;

alias Backend = StorageBackend!FatFs;

immutable FileBackendOps ops = {
    execute: &execute,
    start: &start,
    stop: &stop,
    caps: Backend.ops.caps,
};

bool start(void*)
{
    if (!acquire_file_worker())
        return false;
    version (fs_fatfs_sdmmc) {} else
    {
        bool opened = ow_fatfs_open_image(tconcat(_image[], "\0").ptr);
        _image = String();
        if (!opened)
        {
            release_file_worker();
            return false;
        }
    }
    ow_fatfs_mount();
    _mounted = true;
    return true;
}

void stop(void*)
{
    ow_fatfs_unmount();
    version (fs_fatfs_sdmmc)
        ow_fatfs_close_sdmmc();
    else
        ow_fatfs_close_image();
    _mounted = false;
    release_file_worker();
}

void execute(void* context, ref FileRequest request)
    => submit_file_job(&Backend.run, context, request);

struct FatFs
{
static nothrow @nogc:
    enum name = "fatfs";
    enum flat = false;
    enum directory_name_size = 765;

    int last_error() => ow_fatfs_last_error();

    bool missing() => ow_fatfs_missing();

    bool info(out ulong total, out ulong used)
        => ow_fatfs_info(&total, &used);

    bool stat(const(char)[] path, out ulong size)
        => ow_fatfs_stat(path.ptr, path.length, &size);

    bool remove(const(char)[] path)
        => ow_fatfs_remove(path.ptr, path.length);

    bool mkdir(const(char)[] path)
        => ow_fatfs_mkdir(path.ptr, path.length);

    int open(const(char)[] path, bool write, bool truncate)
        => ow_fatfs_open(path.ptr, path.length, write, truncate);

    ptrdiff_t read(int fd, void[] data)
        => ow_fatfs_read(fd, data.ptr, data.length);

    ptrdiff_t write(int fd, const(void)[] data)
        => ow_fatfs_write(fd, data.ptr, data.length);

    bool close(int fd) => ow_fatfs_close(fd);

    ulong size(int fd) => ow_fatfs_size(fd);

    long seek(int fd, long offset, int whence)
        => ow_fatfs_seek(fd, offset, whence);

    bool set_size(int fd, ulong length) => ow_fatfs_truncate(fd, length);

    bool sync(int fd) => ow_fatfs_sync(fd);

    int dir_open(const(char)[] path)
        => ow_fatfs_dir_open(path.ptr, path.length);

    ptrdiff_t dir_read(int fd, char[] name, out ulong size, out bool directory)
        => ow_fatfs_dir_read(fd, name.ptr, name.length, &size, &directory);

    void dir_close(int fd) => ow_fatfs_dir_close(fd);

    version (fs_fatfs_sdmmc) {} else
        void format(ref FileRequest request)
            => request.complete(ow_fatfs_format() ? Result.success : InternalResult.failed);
}

extern(C)
{
    version (fs_fatfs_sdmmc)
        void ow_fatfs_close_sdmmc();
    else
    {
        bool ow_fatfs_open_image(const(char)* path);
        void ow_fatfs_close_image();
    }
    void ow_fatfs_mount();
    void ow_fatfs_unmount();
    bool ow_fatfs_missing();
    int ow_fatfs_last_error();
    bool ow_fatfs_info(ulong* total, ulong* used);
    bool ow_fatfs_format();
    bool ow_fatfs_stat(const(char)* path, size_t length, ulong* size);
    bool ow_fatfs_remove(const(char)* path, size_t length);
    bool ow_fatfs_mkdir(const(char)* path, size_t length);
    int ow_fatfs_open(const(char)* path, size_t length, bool write, bool truncate);
    bool ow_fatfs_close(int handle);
    ptrdiff_t ow_fatfs_read(int handle, void* data, size_t length);
    ptrdiff_t ow_fatfs_write(int handle, const(void)* data, size_t length);
    ulong ow_fatfs_size(int handle);
    long ow_fatfs_seek(int handle, long offset, int whence);
    bool ow_fatfs_truncate(int handle, ulong length);
    bool ow_fatfs_sync(int handle);
    int ow_fatfs_dir_open(const(char)* path, size_t length);
    ptrdiff_t ow_fatfs_dir_read(int handle, char* name, size_t capacity, ulong* size, bool* directory);
    void ow_fatfs_dir_close(int handle);
}

version (fs_fatfs_sdmmc) {} else version (unittest)
{
    import core.stdc.config : c_long;

    extern(C) int mkstemp(char*);
    extern(C) int ftruncate(int, c_long);
    extern(C) pragma(mangle, "close") int close_fd(int);
    extern(C) int unlink(const(char)*);
}

version (fs_fatfs_sdmmc) {} else
unittest
{
    import manager.fs;
    import driver.fs : FileCaps;

    char[26] image = "/tmp/ow-fatfs-test-XXXXXX\0";
    int fd = mkstemp(image.ptr);
    assert(fd >= 0);
    scope (exit) unlink(image.ptr);
    assert(ftruncate(fd, 4 * 1024 * 1024) == 0);
    assert(close_fd(fd) == 0);

    FileRequest request;
    bool run(scope Result delegate(ref FileRequest) nothrow @nogc submit)
        => !!run_file_request(request, submit);

    import urt.driver.flash : set_ram_flash;

    ubyte[8192] flash;
    set_ram_flash(flash[], 4096);
    scope (exit) set_ram_flash(null, 0);

    bool incompatible_region;
    assert(!mount_filesystem("fat-test", "fatfs", "ram", null, &incompatible_region));
    assert(incompatible_region);
    assert(!mount_filesystem("fat-test", "fatfs", "nonexistent", null, &incompatible_region));
    assert(!incompatible_region);

    const(char)[] mount = "fat-test";
    assert(mount_filesystem(mount, "fatfs", null, image[0 .. $ - 1]));
    assert(!mount_filesystem("fat-duplicate", "fatfs", null, image[0 .. $ - 1]));
    assert(!(file_caps(mount) & FileCaps.atomic_replace));
    assert(run((ref r) => format_filesystem(r, mount)));
    assert(run((ref r) => create_directory(r, "fat-test/data")));

    enum name = "a long name \u00e9.txt";
    enum path = "fat-test/data/" ~ name;
    File file;
    assert(run((ref r) => open(r, file, path, FileOpenMode.ReadWriteTruncate)));
    assert(run((ref r) => write(r, file, "abc")) && request.bytes == 3);
    assert(run((ref r) => write_at(r, file, "e", 4)) && request.bytes == 1);
    ulong pos;
    assert(run((ref r) => get_pos(r, file, pos)) && pos == 3);
    assert(!unmount_filesystem(mount));
    assert(run((ref r) => flush(r, file)));
    assert(run((ref r) => close(r, file)));
    assert(unmount_filesystem(mount));

    assert(mount_filesystem(mount, "fatfs", null, image[0 .. $ - 1]));
    FileAttributes attributes;
    assert(run_file_request(request, (ref r) => get_file_attributes(r, "fat-test/missing", attributes)) == not_found);
    assert(run((ref r) => open(r, file, path, FileOpenMode.ReadExisting)));
    char[8] buffer;
    assert(run((ref r) => read(r, file, buffer[])) && buffer[0 .. request.bytes] == "abc\0e");
    assert(run((ref r) => close(r, file)));

    Directory dir;
    DirEntry entry;
    assert(run((ref r) => open(r, dir, "fat-test/data")));
    assert(run((ref r) => read(r, dir, entry)) && !request.at_end && entry.name == name && entry.size == 5);
    assert(run((ref r) => close(r, dir)));
    assert(run((ref r) => delete_file(r, path)));
    assert(unmount_filesystem(mount));
}
