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

import manager.fs : Command, CommandKind, FileRequest;

import driver.fs : FileBackend, FileBackendOps, FileCaps, Runner;

nothrow @nogc:


// An empty root is the working directory.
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


bool acquire_host_file_worker()
{
    if (_worker_users || start_worker())
    {
        ++_worker_users;
        return true;
    }
    return false;
}

void release_host_file_worker()
{
    if (!--_worker_users)
        stop_worker();
}

void submit_host_file_job(Runner runner, void* context, ref FileRequest request)
    => post(Job(runner, context, &request));


private:

struct HostRoot
{
    String path;
    bool mounted;
}

struct Job
{
    Runner runner;
    void* context;
    FileRequest* request;
}

__gshared HostRoot[4] _roots;
__gshared Thread _worker;
__gshared Mutex _lock;
__gshared Semaphore _wake;
__gshared Array!Job _jobs;
__gshared uint _worker_users;

immutable FileBackendOps ops = {
    execute: &execute,
    start: &start,
    stop: &stop,
    caps: cast(FileCaps)(FileCaps.rename | FileCaps.atomic_replace | FileCaps.directories),
};

bool start(void* context)
{
    if (!acquire_host_file_worker())
        return false;
    if (context)
        (cast(HostRoot*)context).mounted = true;
    return true;
}

void stop(void* context)
{
    release_host_file_worker();
    if (!context)
        return;
    HostRoot* root = cast(HostRoot*)context;
    root.path = String();
    root.mounted = false;
}

void execute(void* context, ref FileRequest request)
    => submit_host_file_job(&run, context, request);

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
    post(Job());
    thread_join(_worker);
    _worker = null;
    _jobs.clear();
    _wake.destroy();
    _lock.destroy();
}

void post(Job job)
{
    _lock.lock();
    _jobs.push_back(job);
    _lock.unlock();
    _wake.signal();
}

void work()
{
    for (;;)
    {
        _wake.wait();
        _lock.lock();
        Job job = _jobs.pop_front();
        _lock.unlock();
        if (!job.request)
            return;
        job.runner(job.context, *job.request);
    }
}

void run(void* context, ref FileRequest request)
{
    Command* c = &request.command();
    const(char)[] root = context ? (cast(HostRoot*)context).path[] : null;
    File* file = c.handle ? cast(File*)c.handle.state : null;
    size_t bytes;
    bool end;
    Result result = Result.success;
    final switch (c.kind)
    {
        case CommandKind.open:
            result = open_file(*c, host_path(root, c.path));
            break;
        case CommandKind.close:
            close(*file);
            free(file);
            break;
        case CommandKind.read:
            result = read(*file, c.buffer, bytes);
            break;
        case CommandKind.read_at:
        case CommandKind.write_at:
        {
            // ReadFile and WriteFile at an OVERLAPPED offset move a synchronous handle's position.
            version (Windows)
                ulong position = get_pos(*file);
            result = c.kind == CommandKind.read_at ? read_at(*file, c.buffer, c.offset, bytes) : write_at(*file, c.data, c.offset, bytes);
            version (Windows)
                set_pos(*file, position);
            break;
        }
        case CommandKind.write:
            result = write(*file, c.data, bytes);
            break;
        case CommandKind.get_size:
            *c.value = get_size(*file);
            break;
        case CommandKind.set_size:
            result = set_size(*file, c.offset);
            break;
        case CommandKind.get_pos:
            *c.value = get_pos(*file);
            break;
        case CommandKind.set_pos:
            result = set_pos(*file, c.offset);
            break;
        case CommandKind.flush:
            result = flush(*file);
            break;
        case CommandKind.stat:
            result = get_file_attributes(host_path(root, c.path), *c.attributes);
            break;
        case CommandKind.rename:
            result = replace(host_path(root, c.path), host_path(root, c.destination));
            break;
        case CommandKind.remove:
            result = delete_file(host_path(root, c.path));
            break;
        case CommandKind.create_directory:
            result = create_directory(host_path(root, c.path));
            break;
        case CommandKind.remove_directory:
            result = remove_directory(host_path(root, c.path));
            break;
        case CommandKind.open_directory:
        case CommandKind.open_directory_for_create:
            result = open_directory(*c, host_path(root, c.path));
            break;
        case CommandKind.read_directory:
            end = !read(*cast(Directory*)c.handle.state, *c.entry);
            break;
        case CommandKind.close_directory:
            close_directory(cast(Directory*)c.handle.state);
            break;
        case CommandKind.format:
        case CommandKind.volume_info:
            assert(false);
    }
    request.complete(result, bytes, end);
}

const(char)[] host_path(const(char)[] root, const(char)[] path)
{
    if (!root.length)
        return path.length ? path : ".";
    if (!path.length)
        return root;
    return root[$ - 1] == '/' ? tconcat(root, path) : tconcat(root, '/', path);
}

Result open_file(ref Command c, const(char)[] path)
{
    File* file = alloc!File();
    if (!file)
        return InternalResult.no_memory;
    Result result = open(*file, path, c.mode, c.flags);
    if (result)
        c.handle.state = file;
    else
        free(file);
    return result;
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

Result open_directory(ref Command c, const(char)[] path)
{
    Directory* dir = alloc!Directory();
    if (!dir)
        return InternalResult.no_memory;
    Result result = open(*dir, path);
    if (result)
        c.handle.state = dir;
    else
        free(dir);
    return result;
}

void close_directory(Directory* dir)
{
    close(*dir);
    free(dir);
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
        bool run(scope Result delegate(ref FileRequest) nothrow @nogc submit)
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
