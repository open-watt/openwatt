module driver.fs.spiffs;

version (fs_spiffs):

import urt.result : InternalResult, Result;

import manager.fs : FileRequest;

import driver.fs : FileBackend, StorageBackend;

nothrow @nogc:


FileBackend spiffs_backend(const(char)[] region = null)
{
    if (_active || region.length >= _label.length)
        return FileBackend();
    foreach (ch; region)
        if (!ch)
            return FileBackend();
    _label[] = 0;
    _label[0 .. region.length] = region;
    return FileBackend(null, &StorageBackend!Spiffs.ops);
}


private:

__gshared char[17] _label;
__gshared bool _active;

// SPIFFS_OBJ_NAME_LEN caps a whole path at 31 characters.
struct Spiffs
{
static nothrow @nogc:
    enum name = "spiffs";
    enum flat = true;
    enum atomic_rename = false;

    bool start()
    {
        _active = ow_spiffs_select(_label[0] ? _label.ptr : null);
        return _active;
    }

    void stop()
    {
        if (ow_spiffs_release())
            _active = false;
    }

    int last_error()
        => ow_spiffs_last_error();

    int scan_open()
        => ow_spiffs_scan_open();

    ptrdiff_t scan_read(int fd, char[] name, out ulong size)
        => ow_spiffs_scan_read(fd, name.ptr, name.length, &size);

    void scan_close(int fd)
        => ow_spiffs_scan_close(fd);

    bool info(out ulong total, out ulong used)
        => ow_spiffs_info(&total, &used) == 0;

    bool stat(const(char)[] path, out ulong size)
        => ow_spiffs_stat(path.ptr, path.length, &size) == 0;

    bool remove(const(char)[] path)
        => ow_spiffs_unlink(path.ptr, path.length) == 0;

    bool rename(const(char)[] from, const(char)[] to)
        => ow_spiffs_rename(from.ptr, from.length, to.ptr, to.length) == 0;

    int open(const(char)[] path, bool write, bool truncate)
        => ow_spiffs_open(path.ptr, path.length, write, truncate);

    ptrdiff_t read(int fd, void[] buffer)
        => ow_spiffs_read(fd, buffer.ptr, buffer.length);

    ptrdiff_t write(int fd, const(void)[] data)
        => ow_spiffs_write(fd, data.ptr, data.length);

    bool close(int fd)
        => ow_spiffs_close(fd) == 0;

    ulong size(int fd)
        => ow_spiffs_size(fd);

    long seek(int fd, long offset, int whence)
        => ow_spiffs_seek(fd, offset, whence);

    bool set_size(int fd, ulong length)
        => ow_spiffs_truncate(fd, length) == 0;

    bool sync(int fd)
        => ow_spiffs_sync(fd) == 0;

    void format(ref FileRequest request)
    {
        if (ow_spiffs_format(&ow_spiffs_formatted, &request) != 0)
            request.complete(InternalResult.failed);
    }
}

alias FormatDone = extern(C) void function(void*, int) nothrow @nogc;

// On the format task.
extern(C) void ow_spiffs_formatted(void* context, int ok)
{
    (cast(FileRequest*)context).complete(ok ? Result.success : InternalResult.failed);
}

extern(C)
{
    bool ow_spiffs_select(const(char)* label);
    bool ow_spiffs_release();
    int ow_spiffs_format(FormatDone done, void* context);
    int ow_spiffs_last_error();
    int ow_spiffs_scan_open();
    ptrdiff_t ow_spiffs_scan_read(int fd, char* name, size_t name_len, ulong* size);
    void ow_spiffs_scan_close(int fd);
    int ow_spiffs_info(ulong* total, ulong* used);
    int ow_spiffs_stat(const(char)* path, size_t path_len, ulong* size);
    int ow_spiffs_unlink(const(char)* path, size_t path_len);
    int ow_spiffs_rename(const(char)* from, size_t from_len, const(char)* to, size_t to_len);
    int ow_spiffs_open(const(char)* path, size_t path_len, bool write, bool truncate);
    ptrdiff_t ow_spiffs_read(int fd, void* buffer, size_t length);
    ptrdiff_t ow_spiffs_write(int fd, const(void)* data, size_t length);
    int ow_spiffs_close(int fd);
    ulong ow_spiffs_size(int fd);
    long ow_spiffs_seek(int fd, long offset, int whence);
    int ow_spiffs_truncate(int fd, ulong length);
    int ow_spiffs_sync(int fd);
}
