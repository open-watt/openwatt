module driver.fs;

version (fs):

import manager.fs : FileRequest;

public import urt.file : DirEntry, FileAttributeFlag, FileAttributes, FileOpenFlags, FileOpenMode;

version (fs_host)
    import driver.fs.host : host_backend;

nothrow @nogc:


enum FileCaps : ubyte
{
    none = 0,
    rename = 1 << 0,
    atomic_replace = 1 << 1,
    format = 1 << 2,
    volume_info = 1 << 3,
    directories = 1 << 4,
}

// execute never blocks; it completes the request exactly once, from any context, now or later.
struct FileBackendOps
{
    void function(void* context, ref FileRequest request) nothrow @nogc execute;
    bool function(void* context) nothrow @nogc start;
    void function(void* context) nothrow @nogc stop;
    FileCaps caps;
}

struct FileBackend
{
nothrow @nogc:
    void* context;
    const(FileBackendOps)* ops;

    bool opCast(T : bool)() const
        => ops !is null;
}

version (Tiny) {} else
FileBackend find_file_backend(const(char)[] name, const(char)[] path = null)
{
    version (fs_host)
        if (name == "host")
            return host_backend(path);
    return FileBackend();
}

FileBackend root_file_backend()
{
    version (fs_host)
        return host_backend();
    else
        return FileBackend();
}
