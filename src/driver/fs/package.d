module driver.fs;

version (fs):

import urt.mem : alloc, free;
import urt.result : InternalResult, Result;

import manager.fs : Command, CommandKind, FileRequest, FileVolumeInfo, not_found;

public import urt.file : DirEntry, FileAttributeFlag, FileAttributes, FileOpenFlags, FileOpenMode;

version (Embedded) {} else
    import driver.fs.host : host_backend;
version (FsLittleFS)
    import driver.fs.littlefs : littlefs_backend;
version (FsSpiffs)
    import driver.fs.spiffs : spiffs_backend;
version (FsTuyaUF)
    import driver.fs.tuya_uf : tuya_uf_backend;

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

enum FileExecutor : ubyte
{
    inline,
}

// execute completes the request exactly once, from any context, now or later.
struct FileBackendOps
{
    void function(void* context, ref FileRequest request) nothrow @nogc execute;
    bool function(void* context) nothrow @nogc start;
    void function(void* context) nothrow @nogc stop;
    FileCaps caps;
    FileExecutor executor;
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
FileBackend find_file_backend(const(char)[] name)
{
    version (Embedded) {} else
        if (name == "host")
            return host_backend();
    version (FsLittleFS)
        if (name == "littlefs")
            return littlefs_backend();
    version (FsSpiffs)
        if (name == "spiffs")
            return spiffs_backend();
    version (FsTuyaUF)
        if (name == "uf")
            return tuya_uf_backend();
    return FileBackend();
}

FileBackend root_file_backend()
{
    version (Embedded)
    {
        version (FsLittleFS)
            return littlefs_backend();
        else version (FsSpiffs)
            return spiffs_backend();
        else version (FsTuyaUF)
            return tuya_uf_backend();
        else
            return FileBackend();
    }
    else
        return host_backend();
}

// A backend over integer descriptors: open/read/write/seek/close plus either dir_* (hierarchical) or scan_* (flat names).
template StorageBackend(Backend)
{
    enum has_rename = __traits(hasMember, Backend, "rename");
    static if (has_rename)
        enum rename_caps = Backend.atomic_rename ? FileCaps.rename | FileCaps.atomic_replace : FileCaps.rename;
    else
        enum rename_caps = FileCaps.none;
    static if (Backend.flat)
        import driver.fs.flat_directory : FlatDirectory;

    immutable FileBackendOps ops = {
        execute: &execute,
        stop: &stop,
        caps: cast(FileCaps)(
            rename_caps |
            (__traits(hasMember, Backend, "format") ? FileCaps.format : FileCaps.none) |
            (__traits(hasMember, Backend, "info") ? FileCaps.volume_info : FileCaps.none) |
            (!Backend.flat ? FileCaps.directories : FileCaps.none)),
    };

    void stop(void*)
    {
        static if (__traits(hasMember, Backend, "stop"))
            Backend.stop();
    }

    void execute(void*, ref FileRequest request)
    {
        Command* c = &request.command();
        size_t bytes;
        bool end;
        Result result = Result.success;
        final switch (c.kind)
        {
            case CommandKind.open:
                result = open(*c);
                break;
            case CommandKind.close:
                result = check(Backend.close(c.handle.fd));
                break;
            case CommandKind.read:
                result = transfer(Backend.read(c.handle.fd, c.buffer), bytes);
                break;
            case CommandKind.write:
                result = transfer(Backend.write(c.handle.fd, c.data), bytes);
                break;
            case CommandKind.read_at:
            case CommandKind.write_at:
                result = transfer_at(*c, bytes);
                break;
            case CommandKind.get_size:
                *c.value = Backend.size(c.handle.fd);
                break;
            case CommandKind.set_size:
                result = check(Backend.set_size(c.handle.fd, c.offset));
                break;
            case CommandKind.get_pos:
                result = get_pos(c.handle.fd, *c.value);
                break;
            case CommandKind.set_pos:
                result = check(Backend.seek(c.handle.fd, c.offset, seek_set) >= 0);
                break;
            case CommandKind.flush:
                result = check(Backend.sync(c.handle.fd));
                break;
            case CommandKind.stat:
                result = Backend.stat(c.path, c.attributes.size) ? Result.success : failure(c.path);
                break;
            case CommandKind.rename:
                static if (has_rename)
                    result = rename(c.path, c.destination);
                else
                    assert(false);
                break;
            case CommandKind.remove:
            case CommandKind.remove_directory:
                result = Backend.remove(c.path) ? Result.success : failure(c.path);
                break;
            case CommandKind.create_directory:
                static if (__traits(hasMember, Backend, "mkdir"))
                    result = check(Backend.mkdir(c.path));
                break;
            case CommandKind.open_directory:
            case CommandKind.open_directory_for_create:
                result = open_directory(*c);
                break;
            case CommandKind.read_directory:
                result = read_directory(*cast(DirectoryState*)c.handle.state, *c.entry, end);
                break;
            case CommandKind.close_directory:
                close_directory(cast(DirectoryState*)c.handle.state);
                break;
            case CommandKind.format:
                static if (__traits(hasMember, Backend, "format"))
                    return Backend.format(request);
                else
                    assert(false);
            case CommandKind.volume_info:
                static if (__traits(hasMember, Backend, "info"))
                {
                    c.volume.name = Backend.name;
                    result = check(Backend.info(c.volume.total, c.volume.used));
                    if (!result)
                        c.volume.backend_error = Backend.last_error();
                }
                else
                    assert(false);
                break;
        }
        request.complete(result, bytes, end);
    }

private:
    enum : int { seek_set = 0, seek_cur = 1, seek_end = 2 }

    struct DirectoryState
    {
        int fd;
        char[256] name = void;
        static if (Backend.flat)
            FlatDirectory flat;
    }

    Result check(bool ok)
        => ok ? Result.success : InternalResult.failed;

    // Absence is proven by a completed scan on a flat backend, by the backend's own error otherwise.
    Result failure(const(char)[] path)
    {
        static if (Backend.flat)
        {
            Result found = FlatDirectory.find!Backend(path);
            return found.system_code == not_found.system_code ? found : InternalResult.failed;
        }
        else static if (__traits(hasMember, Backend, "missing"))
            return Backend.missing() ? not_found : InternalResult.failed;
        else
            return InternalResult.failed;
    }

    static if (has_rename)
    Result rename(const(char)[] source, const(char)[] destination)
    {
        static if (!Backend.atomic_rename)
            Backend.remove(destination);
        return check(Backend.rename(source, destination));
    }

    Result transfer(ptrdiff_t count, out size_t bytes)
    {
        if (count < 0)
            return InternalResult.failed;
        bytes = count;
        return Result.success;
    }

    Result get_pos(int fd, out ulong position)
    {
        long pos = Backend.seek(fd, 0, seek_cur);
        position = pos;
        return check(pos >= 0);
    }

    Result transfer_at(ref Command c, out size_t bytes)
    {
        int fd = c.handle.fd;
        long restore = Backend.seek(fd, 0, seek_cur);
        if (restore < 0 || Backend.seek(fd, c.offset, seek_set) < 0)
            return InternalResult.failed;
        Result result = transfer(c.kind == CommandKind.read_at ? Backend.read(fd, c.buffer) : Backend.write(fd, c.data), bytes);
        Backend.seek(fd, restore, seek_set);
        return result;
    }

    Result open(ref Command c)
    {
        with (FileOpenMode)
        {
            bool write = c.mode != ReadExisting;
            ulong size;
            if (c.mode == ReadWriteExisting && !Backend.stat(c.path, size))
                return failure(c.path);
            int fd = Backend.open(c.path, write, c.mode == WriteTruncate || c.mode == ReadWriteTruncate);
            if (fd < 0)
                return failure(c.path);
            if ((c.mode == WriteAppend || c.mode == ReadWriteAppend) && Backend.seek(fd, 0, seek_end) < 0)
            {
                Backend.close(fd);
                return InternalResult.failed;
            }
            c.handle.fd = fd;
        }
        return Result.success;
    }

    Result open_directory(ref Command c)
    {
        auto dir = alloc!DirectoryState();
        if (!dir)
            return InternalResult.no_memory;
        static if (Backend.flat)
            Result result = c.kind == CommandKind.open_directory_for_create ? dir.flat.open!(Backend, true)(c.path, dir.fd) : dir.flat.open!Backend(c.path, dir.fd);
        else
            Result result = (dir.fd = Backend.dir_open(c.path)) >= 0 ? Result.success : failure(c.path);
        if (!result)
        {
            free(dir);
            return result;
        }
        c.handle.state = dir;
        return Result.success;
    }

    void close_directory(DirectoryState* dir)
    {
        static if (Backend.flat)
            Backend.scan_close(dir.fd);
        else
            Backend.dir_close(dir.fd);
        free(dir);
    }

    Result read_directory(ref DirectoryState dir, ref DirEntry entry, out bool end)
    {
        bool is_dir;
        entry = DirEntry();
        static if (Backend.flat)
        {
            Result result = dir.flat.read!Backend(dir.fd, dir.name[], entry.name, entry.size, is_dir, end);
            if (!result || end)
                return result;
        }
        else
        {
            for (;;)
            {
                ptrdiff_t length = Backend.dir_read(dir.fd, dir.name[], entry.size, is_dir);
                if (length < 0)
                    return InternalResult.failed;
                if (length == 0)
                {
                    end = true;
                    return Result.success;
                }
                entry.name = dir.name[0 .. length];
                if (entry.name != "." && entry.name != "..")
                    break;
            }
        }
        if (is_dir)
            entry.attributes = FileAttributeFlag.Directory;
        return Result.success;
    }
}
