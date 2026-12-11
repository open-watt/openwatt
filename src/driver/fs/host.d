module driver.fs.host;

version (fs_host):

import urt.array : Array;
import urt.file;
import urt.mem : alloc, free;
import urt.mem.temp : tconcat;
import urt.result : InternalResult, Result;
import urt.string : String, make_string;
import urt.sync.mutex : Mutex;
import urt.sync.semaphore : Semaphore;
import urt.thread : Thread, thread_join, thread_spawn;

import manager.fs : FileHandle, FileRequest, FileVolumeInfo, perform_request;

import driver.fs : FileBackend, FileBackendOps, FileCaps, seek_cur, seek_end;

nothrow @nogc:


FileBackend host_backend(const(char)[] root = null)
{
    if (!root.length)
        return FileBackend(null, &ops);
    HostRoot* slot;
    foreach (ref r; _roots)
    {
        if (r.path[] == root)
            return FileBackend(&r, &ops);
        if (!r.mounted && !slot)
            slot = &r;
    }
    if (!slot)
        return FileBackend();
    slot.path = root.make_string();
    return FileBackend(slot, &ops);
}


private:

struct HostRoot
{
    String path;
    bool mounted;
}

__gshared HostRoot[4] _roots;
__gshared Thread _worker;
__gshared Mutex _lock;
__gshared Semaphore _wake;
__gshared Array!(FileRequest*) _jobs;
__gshared uint _mounts;

immutable FileBackendOps ops = {
    execute: &execute,
    start: &start,
    stop: &stop,
    open: &host_open,
    close: &host_close,
    read: &host_read,
    write: &host_write,
    seek: &host_seek,
    size: &host_size,
    set_size: &host_set_size,
    flush: &host_flush,
    stat: &host_stat,
    remove: &host_remove,
    rename: &host_rename,
    create_directory: &host_create_directory,
    open_directory: &host_open_directory,
    read_directory: &host_read_directory,
    close_directory: &host_close_directory,
    caps: cast(FileCaps)(FileCaps.rename | FileCaps.atomic_replace | FileCaps.directories),
};

bool start(void* context)
{
    if (!_mounts++ && !start_worker())
    {
        _mounts = 0;
        return false;
    }
    if (context)
        (cast(HostRoot*)context).mounted = true;
    return true;
}

void stop(void* context)
{
    if (!--_mounts)
        stop_worker();
    if (!context)
        return;
    HostRoot* root = cast(HostRoot*)context;
    root.path = String();
    root.mounted = false;
}

void execute(void*, ref FileRequest request)
{
    post(&request);
}

bool start_worker()
{
    if (!_lock.init())
        return false;
    if (_wake.init())
    {
        _worker = thread_spawn(() { work(); });
        if (_worker)
            return true;
        _wake.destroy();
    }
    _lock.destroy();
    return false;
}

void stop_worker()
{
    post(null);
    thread_join(_worker);
    _worker = null;
    _jobs.clear();
    _wake.destroy();
    _lock.destroy();
}

void post(FileRequest* request)
{
    _lock.lock();
    _jobs.push_back(request);
    _lock.unlock();
    _wake.signal();
}

void work()
{
    for (;;)
    {
        _wake.wait();
        _lock.lock();
        FileRequest* request = _jobs.pop_front();
        _lock.unlock();
        if (!request)
            return;
        perform_request(*request);
    }
}

const(char)[] local(void* context, const(char)[] path)
    => host_path(context ? (cast(HostRoot*)context).path[] : null, path);

Result host_open(void* context, ref FileHandle handle, const(char)[] path, FileOpenMode mode, FileOpenFlags flags)
{
    File* file = alloc!File();
    if (!file)
        return InternalResult.no_memory;
    Result result = open(*file, local(context, path), mode, flags);
    if (result)
        handle.state = file;
    else
        free(file);
    return result;
}

Result host_close(void*, ref FileHandle handle)
{
    File* file = cast(File*)handle.state;
    close(*file);
    free(file);
    return Result.success;
}

Result host_read(void*, ref FileHandle handle, void[] buffer, out size_t bytes)
    => read(*cast(File*)handle.state, buffer, bytes);

Result host_write(void*, ref FileHandle handle, const(void)[] data, out size_t bytes)
    => write(*cast(File*)handle.state, data, bytes);

Result host_seek(void*, ref FileHandle handle, long offset, int whence, out ulong position)
{
    File* file = cast(File*)handle.state;
    position = (whence == seek_cur ? get_pos(*file) : whence == seek_end ? get_size(*file) : 0) + offset;
    return set_pos(*file, position);
}

Result host_size(void*, ref FileHandle handle, out ulong size)
{
    size = get_size(*cast(File*)handle.state);
    return Result.success;
}

Result host_set_size(void*, ref FileHandle handle, ulong size)
    => set_size(*cast(File*)handle.state, size);

Result host_flush(void*, ref FileHandle handle)
    => flush(*cast(File*)handle.state);

Result host_stat(void* context, const(char)[] path, ref FileAttributes attributes)
    => get_file_attributes(local(context, path), attributes);

Result host_remove(void* context, const(char)[] path, bool directory)
    => directory ? remove_directory(local(context, path)) : delete_file(local(context, path));

Result host_rename(void* context, const(char)[] source, const(char)[] destination)
    => replace(local(context, source), local(context, destination));

Result host_create_directory(void* context, const(char)[] path)
    => create_directory(local(context, path));

Result host_open_directory(void* context, ref FileHandle handle, const(char)[] path, bool)
{
    Directory* dir = alloc!Directory();
    if (!dir)
        return InternalResult.no_memory;
    Result result = open(*dir, local(context, path));
    if (result)
        handle.state = dir;
    else
        free(dir);
    return result;
}

Result host_read_directory(void*, ref FileHandle handle, ref DirEntry entry, out bool end)
{
    end = !read(*cast(Directory*)handle.state, entry);
    return Result.success;
}

void host_close_directory(void*, ref FileHandle handle)
{
    Directory* dir = cast(Directory*)handle.state;
    close(*dir);
    free(dir);
}

const(char)[] host_path(const(char)[] root, const(char)[] path)
{
    if (!root.length)
        return path.length ? path : ".";
    if (!path.length)
        return root;
    return root[$ - 1] == '/' ? tconcat(root, path) : tconcat(root, '/', path);
}

Result replace(const(char)[] source, const(char)[] destination)
{
    version (Windows)
    {
        import urt.internal.sys.windows.winbase : MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH, MoveFileExW;
        import urt.mem.temp : twstringz;
        import urt.result : getlasterror_result;

        if (!MoveFileExW(source.twstringz, destination.twstringz, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
            return getlasterror_result();
        return Result.success;
    }
    else
    {
        Result result = rename_file(source, destination);
        if (result)
            result = sync_parent(destination);
        return result;
    }
}

version (Posix)
Result sync_parent(const(char)[] path)
{
    const(char)[] parent = ".";
    foreach_reverse (i, c; path)
    {
        if (c == '/')
        {
            parent = i ? path[0 .. i] : "/";
            break;
        }
    }
    File directory;
    Result result = open(directory, parent, FileOpenMode.ReadExisting);
    if (!result)
        return result;
    result = flush(directory);
    close(directory);
    return result;
}

unittest
{
    import manager.fs : mount_filesystem, report_backend_stack, unmount_filesystem;
    import driver.fs : stack_workload;

    assert(host_path(null, null) == "." && host_path("a", "b") == "a/b" && host_path("/", "etc") == "/etc" && host_path("C:/", "x") == "C:/x");
    assert(create_directory("fs_host_test.tmp"));

    {
        import fs = manager.fs;
        alias FileRequest = fs.FileRequest;

        FileRequest request;
        bool run(scope void delegate(ref FileRequest) nothrow @nogc submit)
            => !!fs.run_file_request(request, submit);

        fs.File file;
        fs.Directory dir;
        DirEntry entry;
        FileAttributes attributes;
        char[8] buffer;

        assert(fs.mount_filesystem("cwd", host_backend()));
        assert(fs.mount_filesystem("host", host_backend("fs_host_test.tmp")));
        assert(fs.mount_filesystem("top", host_backend("/")));
        assert(!fs.mount_filesystem("cwd2", host_backend()));
        assert(!fs.mount_filesystem("host2", host_backend("fs_host_test.tmp")));
        assert(run((ref r) => fs.open(r, dir, "top")));
        assert(run((ref r) => fs.read(r, dir, entry)) && !request.at_end);
        assert(run((ref r) => fs.close(r, dir)));
        assert(run((ref r) => fs.create_directory(r, "host/sub")));
        static immutable string[2] names = ["host/sub/f", "host/sub/g"];
        foreach (name; names)
        {
            assert(run((ref r) => fs.open(r, file, name, FileOpenMode.WriteTruncate)));
            assert(run((ref r) => fs.write(r, file, name[$ - 1 .. $])));
            assert(run((ref r) => fs.close(r, file)));
        }
        assert(run((ref r) => fs.rename_file(r, "host/sub/f", "host/sub/g")));
        assert(!run((ref r) => fs.rename_file(r, "host/sub/missing", "host/sub/g")));
        fs.rename_file(request, "host/sub/g", "host/sub/g");
        fs.process_file_completions(() => !request.pending);
        assert(run((ref r) => fs.open(r, dir, "/host/sub/")));
        assert(run((ref r) => fs.read(r, dir, entry)) && !request.at_end && entry.name == "g" && entry.size == 1);
        assert(run((ref r) => fs.read(r, dir, entry)) && request.at_end);
        assert(run((ref r) => fs.close(r, dir)));
        assert(run((ref r) => fs.open(r, file, "host/sub/g", FileOpenMode.ReadExisting)));
        assert(run((ref r) => fs.read(r, file, buffer[])) && buffer[0 .. request.bytes] == "f");
        assert(fs.unmount_filesystem("host") == false);
        assert(run((ref r) => fs.close(r, file)));
        assert(run((ref r) => fs.get_file_attributes(r, "host/sub/g", attributes)) && attributes.size == 1);
        assert(run((ref r) => fs.get_file_attributes(r, "cwd/fs_host_test.tmp/sub/g", attributes)) && attributes.size == 1);
        assert(run((ref r) => fs.delete_file(r, "host/sub/g")));
        assert(!run((ref r) => fs.get_file_attributes(r, "host/sub/g", attributes)));
        assert(run((ref r) => fs.remove_directory(r, "host/sub")));
        assert(fs.unmount_filesystem("host") && fs.unmount_filesystem("top") && fs.unmount_filesystem("cwd"));
        assert(fs.mount_filesystem("host", host_backend("fs_host_test.tmp")) && fs.unmount_filesystem("host"));
    }

    report_backend_stack("host");
    assert(mount_filesystem("conf", host_backend("fs_host_test.tmp")));
    stack_workload("host");
    assert(unmount_filesystem("conf"));
    assert(remove_directory("fs_host_test.tmp"));
}
