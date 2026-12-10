module driver.fs;

version (fs):

import urt.array : Array;
import urt.mem : alloc, free;
import urt.result : InternalResult, Result;
import urt.time : MonoTime;

import manager : EventPriority, register_doorbell, ring;
import manager.fs : Command, CommandKind, FileRequest, FileVolumeInfo, not_found;

public import urt.file : DirEntry, FileAttributeFlag, FileAttributes, FileOpenFlags, FileOpenMode;

version (fs_host)
    import driver.fs.host : host_backend;
version (fs_fatfs)
    import driver.fs.fatfs : fatfs_backend;
version (fs_littlefs)
    import driver.fs.littlefs : littlefs_backend;
version (fs_spiffs)
    import driver.fs.spiffs : spiffs_backend;
version (fs_tuya_uf)
    import driver.fs.tuya_uf : tuya_uf_backend;

version (fs_littlefs) version = NamedFileRegion;
else version (fs_fatfs) version = NamedFileRegion;

version (FreeRTOS) {}
else version (Beken)
{
    version = PreemptibleFileWorker;
    import urt.driver.bk7231.preempt_worker : preemptible_worker_port;
}
else version (CortexMPreemptibleWorker)
{
    version = PreemptibleFileWorker;
    import urt.driver.cortex_m.preempt_worker : preemptible_worker_port;
}
version (PreemptibleFileWorker)
    import urt.async : PreemptibleWorker;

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

version (NamedFileRegion)
{
    private enum StorageRegionKind : ubyte
    {
        unknown,
        raw_flash,
        sectors,
    }

    private StorageRegionKind storage_region_kind(const(char)[] name)
    {
        import urt.driver.flash : has_flash;

        version (fs_fatfs_sdmmc)
            if (name == "sd0")
                return StorageRegionKind.sectors;
        static if (has_flash)
        {
            import urt.driver.flash : FlashPartition, find_flash_partition;

            FlashPartition partition;
            if (find_flash_partition(name, partition))
                return StorageRegionKind.raw_flash;
        }
        return StorageRegionKind.unknown;
    }
}

version (Tiny) {} else
FileBackend find_file_backend(const(char)[] name, const(char)[] region, const(char)[] path,
    bool* incompatible_region = null)
{
    if (incompatible_region)
        *incompatible_region = false;
    if (path.length)
    {
        if (region.length)
            return FileBackend();
        version (fs_host)
            if (name == "host")
                return host_backend(path);
        version (fs_fatfs_sdmmc) {} else version (fs_fatfs)
            if (name == "fatfs")
                return fatfs_backend(path);
        return FileBackend();
    }
    if (!region.length)
        return FileBackend();
    version (NamedFileRegion)
        if (name == "littlefs" || name == "fatfs")
        {
            StorageRegionKind kind = storage_region_kind(region);
            StorageRegionKind expected = name == "littlefs" ? StorageRegionKind.raw_flash : StorageRegionKind.sectors;
            if (kind != expected)
            {
                if (incompatible_region)
                    *incompatible_region = kind != StorageRegionKind.unknown;
                return FileBackend();
            }
        }
    version (fs_littlefs)
        if (name == "littlefs")
            return littlefs_backend(region);
    version (fs_fatfs_sdmmc)
        if (name == "fatfs")
            return fatfs_backend();
    version (fs_spiffs)
        if (name == "spiffs")
            return spiffs_backend(region);
    version (fs_tuya_uf)
        if (name == "uf" && region == "uf")
            return tuya_uf_backend();
    return FileBackend();
}

FileBackend root_file_backend()
{
    version (fs_host)
        return host_backend();
    else version (fs_littlefs)
        return littlefs_backend();
    else version (fs_spiffs)
        return spiffs_backend();
    else version (fs_tuya_uf)
        return tuya_uf_backend();
    else
        return FileBackend();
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

    static if (__traits(hasMember, Backend, "start"))
    {
        bool start(void*)
            => Backend.start();
        enum start_backend = &start;
    }
    else
        enum start_backend = null;

    immutable FileBackendOps ops = {
        execute: &execute,
        start: start_backend,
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

    void execute(void* context, ref FileRequest request)
    {
        run_serially(&run, context, request);
    }

    void run(void*, ref FileRequest request)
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
        static if (__traits(hasMember, Backend, "directory_name_size"))
            char[Backend.directory_name_size] name = void;
        else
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
        {
            ulong size;
            if (!Backend.stat(source, size))
                return failure(source);
            if (source == destination)
                return Result.success;
            Backend.remove(destination);
        }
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

version (unittest)
{
    // Every request kind, the whole-file transfers and the config users, against a backend mounted at "conf".
    void stack_workload(const(char)[] backend)
    {
        import urt.io : writeln;
        import urt.string : startsWith;
        import manager.config_revision : ConfigRevisions, erase_config_revisions, load_config_revision, newest_config_revision, save_config_revision;
        import manager.fs;
        import manager.secret : flush_secret_store, load_secret_store, secret_store_file, store_secret_material;

        FileRequest request;
        bool run(scope Result delegate(ref FileRequest) nothrow @nogc submit)
            => !!run_file_request(request, submit);

        FileTransfer transfer;
        ConfigRevisions revisions;
        void settle()
        {
            process_file_completions(() => !revisions.pending);
        }

        writeln("fs stack: workload on ", backend);
        {
            File file;
            ulong value;
            char[16] buffer;
            assert(run((ref r) => open(r, file, "conf/io.bin", FileOpenMode.WriteTruncate)));
            assert(run((ref r) => write(r, file, "hello world")) && request.bytes == 11);
            assert(run((ref r) => write_at(r, file, "W", 6)));
            assert(run((ref r) => flush(r, file)));
            assert(run((ref r) => get_size(r, file, value)) && value == 11);
            assert(run((ref r) => set_pos(r, file, 2)));
            assert(run((ref r) => get_pos(r, file, value)) && value == 2);
            assert(run((ref r) => close(r, file)));
            assert(run((ref r) => open(r, file, "conf/io.bin", FileOpenMode.ReadExisting)));
            assert(run((ref r) => read_at(r, file, buffer[], 6)) && buffer[0 .. request.bytes] == "World");
            assert(run((ref r) => read(r, file, buffer[])) && buffer[0 .. request.bytes] == "hello World");
            assert(run((ref r) => close(r, file)));
            report_backend_stack("file io");
        }
        {
            Directory dir;
            DirEntry entry;
            FileAttributes attributes;
            assert(run((ref r) => create_directory(r, "conf/sub")));
            assert(run_file_transfer(transfer, (ref t) => save_file(t, "conf/sub/a", "a")));
            assert(run((ref r) => open(r, dir, "conf/sub")));
            assert(run((ref r) => read(r, dir, entry)) && !request.at_end && entry.name == "a");
            assert(run((ref r) => read(r, dir, entry)) && request.at_end);
            assert(run((ref r) => close(r, dir)));
            assert(run((ref r) => rename_file(r, "conf/sub/a", "conf/sub/b")));
            assert(run((ref r) => get_file_attributes(r, "conf/sub/b", attributes)) && attributes.size == 1);
            assert(run((ref r) => delete_file(r, "conf/sub/b")));
            assert(run((ref r) => remove_directory(r, "conf/sub")));
            assert(run((ref r) => delete_file(r, "conf/io.bin")));
            report_backend_stack("directory");
        }
        {
            assert(run_file_transfer(transfer, (ref t) => save_file(t, "conf/whole", "part one, ", "part two")));
            assert(run_file_transfer(transfer, (ref t) => load_file(t, "conf/whole")) && cast(char[])transfer.data == "part one, part two");
            free(transfer.data);
            transfer.data = null;
            assert(run((ref r) => delete_file(r, "conf/whole")));
            report_backend_stack("whole files");
        }
        {
            assert(save_config_revision(revisions, "conf/rev", "first") == Result.success);
            settle();
            assert(revisions.result && revisions.revision == 1);
            assert(save_config_revision(revisions, "conf/rev", "second") == Result.success);
            settle();
            assert(revisions.result && revisions.revision == 2);
            assert(newest_config_revision(revisions, "conf/rev") == Result.success);
            settle();
            assert(revisions.result && revisions.revision == 2);
            assert(load_config_revision(revisions, "conf/rev") == Result.success);
            settle();
            assert(revisions.result && revisions.data.startsWith("second\n"));
            free(revisions.data);
            revisions.data = null;
            assert(erase_config_revisions(revisions, "conf/rev") == Result.success);
            settle();
            assert(revisions.result);
            report_backend_stack("config revisions");
        }
        {
            static immutable ubyte[4] hash = [1, 2, 3, 4];
            ubyte[8] plain = [9, 8, 7, 6, 5, 4, 3, cast(ubyte)backend.length];
            static void settled(void* done, Result) nothrow @nogc
            {
                *cast(bool*)done = true;
            }
            bool done;
            assert(load_secret_store(&settled, &done) == Result.success);
            process_file_completions(() => done);
            store_secret_material(hash[], plain[]);
            done = false;
            Result flushed;
            assert(flush_secret_store(&settled, &done, flushed));
            process_file_completions(() => done);
            assert(erase_config_revisions(revisions, secret_store_file) == Result.success);
            settle();
            assert(revisions.result);
            report_backend_stack("secrets");
        }
        {
            FileRequest second;
            File file;
            FileAttributes attributes;
            char[4] buffer;
            assert(!run((ref r) => open(r, file, "conf/missing", FileOpenMode.ReadExisting)) && !file.is_open());
            assert(run_file_request(request, (ref r) => get_file_attributes(r, "conf/a//b", attributes)) == InternalResult.invalid_parameter);
            assert(run((ref r) => open(r, file, "conf/busy", FileOpenMode.WriteTruncate)));
            assert(read(request, file, buffer[]) == Result.success);
            assert(read(second, file, buffer[]) == file_busy);
            process_file_completions(() => !request.pending);
            assert(run_file_request(second, (ref r) => close(r, file)));
            assert(run((ref r) => delete_file(r, "conf/busy")));
            report_backend_stack("refusals");
        }
    }
}

private:

alias Runner = void function(void* context, ref FileRequest request) nothrow @nogc;

struct Job
{
    Runner run;
    void* context;
    FileRequest* request;
}

__gshared Array!Job _jobs;
__gshared Job _current;
__gshared ubyte _doorbell = ubyte.max;

version (PreemptibleFileWorker)
{
    enum worker_stack = 2560;
    __gshared PreemptibleWorker _worker;
}

// Synchronous backends run one request at a time: on a preemptible worker where the platform has one, else inline.
void run_serially(Runner run, void* context, ref FileRequest request)
{
    if (_doorbell == ubyte.max)
    {
        _doorbell = register_doorbell(&step, EventPriority.control);
        version (PreemptibleFileWorker)
            _worker.init(preemptible_worker_port(), worker_stack);
    }
    _jobs.push_back(Job(run, context, &request));
    ring(_doorbell);
}

// One request, or one timeslice of it, per ring, so the main loop runs between them.
void step(MonoTime)
{
    version (PreemptibleFileWorker)
    {
        if (_worker.pending())
            _worker.resume();
        else if (_jobs.length)
        {
            _current = _jobs.pop_front();
            if (!_worker.submit(&run_current, null, null))
                _current.request.complete(InternalResult.no_memory);
        }
        if (_worker.pending() || _jobs.length)
            ring(_doorbell);
    }
    else if (_jobs.length)
    {
        _current = _jobs.pop_front();
        run_current(null);
        if (_jobs.length)
            ring(_doorbell);
    }
}

void run_current(void*)
{
    version (Embedded)
        enum probe = false;
    else version (unittest)
        enum probe = true;
    else
        enum probe = false;
    static if (probe)
    {
        import manager.fs : backend_high_water, backend_probe_span, paint_stack, stack_used;
        uint origin;
        size_t top = paint_stack(backend_probe_span);
        _current.run(_current.context, *_current.request);
        size_t used = stack_used(top, backend_probe_span, cast(size_t)&origin);
        size_t* high = &backend_high_water[_current.request.command().kind];
        *high = used > *high ? used : *high;
    }
    else
        _current.run(_current.context, *_current.request);
}
