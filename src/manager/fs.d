module manager.fs;

version (fs):

import urt.atomic : MemoryOrder, atomicLoad, atomicStore;
import urt.file : FileResult, file_result;
import urt.fibre : AwakenEvent, is_in_fibre, yield;
import urt.result : Result;
import urt.string : String, make_string;
import urt.time : MonoTime;
import urt.util : InPlace;

import manager : EventPriority, register_doorbell, ring;
import manager.plugin : DeclareStaticModule;

public import driver.fs : DirEntry, FileAttributeFlag, FileAttributes, FileBackend, FileCaps, FileOpenFlags, FileOpenMode;
version (Tiny) {} else
    public import driver.fs : find_file_backend;

import driver.fs : FileExecutor;

version (Windows)
    import urt.internal.sys.windows.winerror : ERROR_FILE_NOT_FOUND;
else
    import urt.internal.stdc.errno : ENOENT;

nothrow @nogc:


enum FileAdmission : ubyte
{
    accepted,
    busy,
    invalid,
    unsupported,
    unmounted,
}

version (Windows)
    enum Result not_found = Result(ERROR_FILE_NOT_FOUND);
else
    enum Result not_found = Result(ENOENT);

bool missing(Result result)
    => result.system_code == not_found.system_code || file_result(result) == FileResult.NotFound;

alias FileCompletion = void function(ref FileRequest request) nothrow @nogc;

struct FileVolumeInfo
{
    const(char)[] name;
    ulong total;
    ulong used;
    uint open_handles;
    int backend_error;
}

struct File
{
nothrow @nogc:
    @disable this(this);

    bool is_open() const
        => _handle._mount !is null;

private:
    FileHandle _handle;
}

struct Directory
{
nothrow @nogc:
    @disable this(this);

    bool is_open() const
        => _handle._mount !is null;

private:
    FileHandle _handle;
}

// Paths, buffers, outputs and the handle are borrowed until the callback; one request per handle at a time.
FileAdmission open(ref FileRequest request, ref File file, const(char)[] path, FileOpenMode mode, FileOpenFlags flags = FileOpenFlags.None)
    => submit(request, Command(CommandKind.open, mode, flags, path, null, &file._handle));

FileAdmission close(ref FileRequest request, ref File file)
    => submit(request, Command(CommandKind.close, handle: &file._handle));

FileAdmission read(ref FileRequest request, ref File file, void[] buffer)
    => submit(request, Command(CommandKind.read, handle: &file._handle, buffer: buffer));

FileAdmission read_at(ref FileRequest request, ref File file, void[] buffer, ulong offset)
    => submit(request, Command(CommandKind.read_at, handle: &file._handle, buffer: buffer, offset: offset));

FileAdmission write(ref FileRequest request, ref File file, const(void)[] data)
    => submit(request, Command(CommandKind.write, handle: &file._handle, data: data));

FileAdmission write_at(ref FileRequest request, ref File file, const(void)[] data, ulong offset)
    => submit(request, Command(CommandKind.write_at, handle: &file._handle, data: data, offset: offset));

FileAdmission get_size(ref FileRequest request, ref File file, ref ulong size)
    => submit(request, Command(CommandKind.get_size, handle: &file._handle, value: &size));

FileAdmission set_size(ref FileRequest request, ref File file, ulong size)
    => submit(request, Command(CommandKind.set_size, handle: &file._handle, offset: size));

FileAdmission get_pos(ref FileRequest request, ref File file, ref ulong position)
    => submit(request, Command(CommandKind.get_pos, handle: &file._handle, value: &position));

FileAdmission set_pos(ref FileRequest request, ref File file, ulong position)
    => submit(request, Command(CommandKind.set_pos, handle: &file._handle, offset: position));

FileAdmission flush(ref FileRequest request, ref File file)
    => submit(request, Command(CommandKind.flush, handle: &file._handle));

FileAdmission get_file_attributes(ref FileRequest request, const(char)[] path, ref FileAttributes attributes)
    => submit(request, Command(CommandKind.stat, path: path, attributes: &attributes));

// An existing destination is replaced, atomically where the mount has FileCaps.atomic_replace.
FileAdmission rename_file(ref FileRequest request, const(char)[] source, const(char)[] destination)
    => submit(request, Command(CommandKind.rename, path: source, destination: destination));

FileAdmission delete_file(ref FileRequest request, const(char)[] path)
    => submit(request, Command(CommandKind.remove, path: path));

FileAdmission create_directory(ref FileRequest request, const(char)[] path)
    => submit(request, Command(CommandKind.create_directory, path: path));

FileAdmission remove_directory(ref FileRequest request, const(char)[] path)
    => submit(request, Command(CommandKind.remove_directory, path: path));

FileAdmission open(ref FileRequest request, ref Directory directory, const(char)[] path)
    => submit(request, Command(CommandKind.open_directory, path: path, handle: &directory._handle));

// A flat mount lists a prefix before its first file exists.
FileAdmission open_for_create(ref FileRequest request, ref Directory directory, const(char)[] path)
    => submit(request, Command(CommandKind.open_directory_for_create, path: path, handle: &directory._handle));

// The entry's name lives until the next read or the close.
FileAdmission read(ref FileRequest request, ref Directory directory, ref DirEntry entry)
    => submit(request, Command(CommandKind.read_directory, handle: &directory._handle, entry: &entry));

FileAdmission close(ref FileRequest request, ref Directory directory)
    => submit(request, Command(CommandKind.close_directory, handle: &directory._handle));

FileAdmission format_filesystem(ref FileRequest request, const(char)[] mount_point)
    => submit(request, Command(CommandKind.format, path: mount_point));

FileAdmission get_volume_info(ref FileRequest request, const(char)[] path, ref FileVolumeInfo info)
    => submit(request, Command(CommandKind.volume_info, path: path, volume: &info));

// Main thread only; the request is settled and the result readable when this returns accepted.
FileAdmission await_file(ref FileRequest request, scope FileAdmission delegate(ref FileRequest) nothrow @nogc submit_request)
{
    assert(is_in_fibre());
    request.callback = null;
    FileAdmission admission = submit_request(request);
    if (admission != FileAdmission.accepted)
        return admission;
    auto settled = InPlace!Settled(&request);
    while (!settled.ready())
        yield(settled);
    if (request.pending())
    {
        unlink(request);
        settle(request);
    }
    return admission;
}

bool mount_filesystem(const(char)[] prefix, FileBackend backend)
{
    if (!backend || !normalise(prefix))
        return false;
    Mount* free_slot;
    foreach (ref m; _mounts)
    {
        if (!m.backend)
            free_slot = free_slot ? free_slot : &m;
        else if (m.prefix[] == prefix || (m.backend.ops is backend.ops && m.backend.context is backend.context))
            return false;
    }
    if (!free_slot || (backend.ops.start && !backend.ops.start(backend.context)))
        return false;
    free_slot.prefix = prefix.make_string();
    free_slot.backend = backend;
    return true;
}

version (Tiny) {} else
bool mount_filesystem(const(char)[] prefix, const(char)[] backend)
    => mount_filesystem(prefix, find_file_backend(backend));

bool unmount_filesystem(const(char)[] prefix)
{
    if (!normalise(prefix))
        return false;
    foreach (ref m; _mounts)
    {
        if (!m.backend || m.prefix[] != prefix)
            continue;
        if (m.handles || m.in_flight)
            return false;
        stop(m);
        return true;
    }
    return false;
}

FileCaps file_caps(const(char)[] path)
{
    Mount* mount;
    return resolve(path, mount) == FileAdmission.accepted ? mount.backend.ops.caps : FileCaps.none;
}

struct FileRequest
{
nothrow @nogc:
    @disable this(this);

    FileCompletion callback;
    void* user_data;

    bool pending() const
        => _mount !is null;

    Result result() const
        => _result;

    size_t bytes() const
        => _bytes;

    bool at_end() const
        => _end;

    ref Command command() return
        => _command;

    // Exactly once per accepted request, from any context but an ISR.
    void complete(Result result, size_t bytes = 0, bool at_end = false)
    {
        _result = result;
        _bytes = bytes;
        _end = at_end;
        atomicStore!(MemoryOrder.release)(_done, true);
        ring(_doorbell);
    }

private:
    Command _command;
    Result _result;
    size_t _bytes;
    Mount* _mount;
    FileRequest* _next;
    shared bool _done;
    bool _end;
}

enum CommandKind : ubyte
{
    open, close, read, read_at, write, write_at, get_size, set_size, get_pos, set_pos, flush,
    stat, rename, remove, create_directory, remove_directory,
    open_directory, open_directory_for_create, read_directory, close_directory,
    format, volume_info,
}

struct Command
{
    CommandKind kind;
    FileOpenMode mode;
    FileOpenFlags flags;
    const(char)[] path;
    const(char)[] destination;
    FileHandle* handle;
    union
    {
        void[] buffer;
        const(void)[] data;
    }
    union
    {
        ulong* value;
        FileAttributes* attributes;
        FileVolumeInfo* volume;
        DirEntry* entry;
    }
    ulong offset;
}

struct FileHandle
{
    union
    {
        void* state;
        int fd;
    }

private:
    Mount* _mount;
    bool _busy;
}

struct FileSystemModule
{
    mixin DeclareStaticModule!"fs";
nothrow @nogc:

    static void init()
    {
        _doorbell = register_doorbell(&deliver, EventPriority.control);
    }

    static void deinit()
    {
        deliver(MonoTime());
        foreach_reverse (ref m; _mounts)
            if (m.backend)
                stop(m);
    }
}


private:

struct Mount
{
    String prefix;
    FileBackend backend;
    ushort handles;
    ushort in_flight;
    bool formatting;
}

__gshared Mount[4] _mounts;
__gshared FileRequest* _pending_head;
__gshared FileRequest* _pending_tail;
__gshared ubyte _doorbell;

final class Settled : AwakenEvent
{
nothrow @nogc:
    FileRequest* request;

    this(FileRequest* request)
    {
        this.request = request;
    }

    override bool ready()
        => !request.pending() || atomicLoad!(MemoryOrder.acquire)(request._done);
}

FileAdmission submit(ref FileRequest request, Command command)
{
    if (request.pending())
        return FileAdmission.invalid;
    Mount* mount;
    FileAdmission admission = route(command, mount);
    if (admission != FileAdmission.accepted)
        return admission;
    FileCaps needs = required_caps(command.kind);
    if ((mount.backend.ops.caps & needs) != needs)
        return FileAdmission.unsupported;
    if (mount.formatting || (command.kind == CommandKind.format && (mount.handles || mount.in_flight)))
        return FileAdmission.busy;

    if (command.kind == CommandKind.format)
        mount.formatting = true;
    else if (command.kind == CommandKind.volume_info)
        command.volume.open_handles = mount.handles;
    if (command.handle)
        command.handle._busy = true;
    ++mount.in_flight;
    request._command = command;
    request._mount = mount;
    request._next = null;
    atomicStore!(MemoryOrder.relaxed)(request._done, false);
    if (_pending_tail)
        _pending_tail._next = &request;
    else
        _pending_head = &request;
    _pending_tail = &request;

    final switch (mount.backend.ops.executor)
    {
        case FileExecutor.inline:
            mount.backend.ops.execute(mount.backend.context, request);
            break;
    }
    return FileAdmission.accepted;
}

FileAdmission route(ref Command command, out Mount* mount)
{
    bool opens = command.kind == CommandKind.open || command.kind == CommandKind.open_directory || command.kind == CommandKind.open_directory_for_create;
    if (command.handle && !opens)
    {
        mount = command.handle._mount;
        if (!mount)
            return FileAdmission.invalid;
        return command.handle._busy ? FileAdmission.busy : FileAdmission.accepted;
    }
    if (command.handle && (command.handle._mount || command.handle._busy))
        return FileAdmission.invalid;
    FileAdmission admission = resolve(command.path, mount);
    if (admission != FileAdmission.accepted)
        return admission;
    if (command.kind == CommandKind.format && command.path.length)
        return FileAdmission.invalid;
    if (command.kind == CommandKind.rename)
    {
        Mount* destination;
        admission = resolve(command.destination, destination);
        if (admission != FileAdmission.accepted)
            return admission;
        if (destination !is mount)
            return FileAdmission.unsupported;
    }
    return FileAdmission.accepted;
}

FileAdmission resolve(ref const(char)[] path, out Mount* mount)
{
    if (!normalise(path))
        return FileAdmission.invalid;
    size_t best;
    foreach (ref m; _mounts)
    {
        size_t n = m.prefix.length;
        if (!m.backend || (mount && n <= best) || n > path.length || (n && n < path.length && path[n] != '/') || m.prefix[] != path[0 .. n])
            continue;
        mount = &m;
        best = n;
    }
    if (!mount)
        return FileAdmission.unmounted;
    path = best == path.length ? null : path[best ? best + 1 : 0 .. $];
    return FileAdmission.accepted;
}

bool normalise(ref const(char)[] path)
{
    if (path.length && path[0] == '/')
        path = path[1 .. $];
    if (path.length && path[$ - 1] == '/')
        path = path[0 .. $ - 1];
    if (path.length > 1023)
        return false;
    size_t start;
    foreach (i; 0 .. path.length + 1)
    {
        if (i < path.length && path[i] != '/')
        {
            if (path[i] == '\\' || path[i] == ':' || path[i] == '\0')
                return false;
            continue;
        }
        const(char)[] component = path[start .. i];
        if (path.length && (component.length == 0 || component == "." || component == ".."))
            return false;
        start = i + 1;
    }
    return true;
}

FileCaps required_caps(CommandKind kind)
{
    switch (kind)
    {
        case CommandKind.rename: return FileCaps.rename;
        case CommandKind.format: return FileCaps.format;
        case CommandKind.volume_info: return FileCaps.volume_info;
        default: return FileCaps.none;
    }
}

void deliver(MonoTime)
{
    FileRequest* request = _pending_head;
    while (request)
    {
        FileRequest* next = request._next;
        if (atomicLoad!(MemoryOrder.acquire)(request._done))
        {
            unlink(*request);
            settle(*request);
            if (request.callback)
                request.callback(*request);
        }
        request = next;
    }
}

void unlink(ref FileRequest request)
{
    FileRequest* previous;
    for (FileRequest* r = _pending_head; r !is &request; r = r._next)
        previous = r;
    (previous ? previous._next : _pending_head) = request._next;
    if (_pending_tail is &request)
        _pending_tail = previous;
}

void settle(ref FileRequest request)
{
    Mount* mount = request._mount;
    request._mount = null;
    --mount.in_flight;
    Command* c = &request._command;
    switch (c.kind)
    {
        case CommandKind.format:
            mount.formatting = false;
            break;
        case CommandKind.open:
        case CommandKind.open_directory:
        case CommandKind.open_directory_for_create:
            if (request._result)
            {
                c.handle._mount = mount;
                ++mount.handles;
            }
            break;
        case CommandKind.close:
        case CommandKind.close_directory:
            c.handle._mount = null;
            --mount.handles;
            break;
        default:
            break;
    }
    if (c.handle)
        c.handle._busy = false;
}

void stop(ref Mount mount)
{
    if (mount.backend.ops.stop)
        mount.backend.ops.stop(mount.backend.context);
    mount = Mount();
}


unittest
{
    import urt.result : InternalResult;
    import driver.fs : FileBackendOps;

    static struct Fake
    {
    nothrow @nogc:
        FileRequest*[8] queue;
        uint queued;
        bool inline;
        bool stopped;

        static void execute(void* context, ref FileRequest request)
        {
            auto self = cast(Fake*)context;
            self.queue[self.queued++] = &request;
            if (self.inline)
                self.finish(self.queued - 1);
        }

        static void stop(void* context)
        {
            (cast(Fake*)context).stopped = true;
        }

        void finish(uint i, Result result = Result.success, size_t bytes = 0)
        {
            Command* c = &queue[i].command();
            if (c.kind == CommandKind.open && result)
                c.handle.fd = 7;
            else if (c.kind == CommandKind.stat)
                c.attributes.size = c.path.length;
            queue[i].complete(result, bytes);
        }
    }

    static immutable FileBackendOps rich = { execute: &Fake.execute, stop: &Fake.stop, caps: cast(FileCaps)(FileCaps.rename | FileCaps.format) };
    static immutable FileBackendOps plain = { execute: &Fake.execute, stop: &Fake.stop };

    static struct Log
    {
        static __gshared char[16] order;
        static __gshared uint length;
        static __gshared FileRequest* resubmit;
        static __gshared FileAttributes again;
    nothrow @nogc:
        static void note(ref FileRequest request)
        {
            assert(!request.pending());
            order[length++] = cast(char)cast(size_t)request.user_data;
            if (&request is resubmit)
            {
                resubmit = null;
                assert(get_file_attributes(request, "again", again) == FileAdmission.accepted);
            }
        }
        static const(char)[] seen()
            => order[0 .. length];
    }

    Fake root, data;
    FileAttributes attributes;
    FileRequest request;
    request.callback = &Log.note;
    request.user_data = cast(void*)'s';

    assert(get_file_attributes(request, "x", attributes) == FileAdmission.unmounted);
    assert(mount_filesystem("/data/", FileBackend(&data, &plain)));
    assert(!mount_filesystem("data", FileBackend(&root, &rich)));
    assert(!mount_filesystem("", FileBackend(&data, &plain)));
    assert(!mount_filesystem("a//b", FileBackend(&root, &rich)));
    assert(get_file_attributes(request, "database/x", attributes) == FileAdmission.unmounted);
    assert(mount_filesystem("/", FileBackend(&root, &rich)));
    assert(file_caps("/database") == rich.caps && file_caps("data/x") == plain.caps && file_caps("data") == plain.caps);
    static immutable string[7] bad_paths = ["a//b", "../x", "a/./b", "a/..", "C:/x", "a\\b", "a//"];
    foreach (bad; bad_paths)
        assert(get_file_attributes(request, bad, attributes) == FileAdmission.invalid);

    assert(get_file_attributes(request, "/database/x", attributes) == FileAdmission.accepted);
    assert(root.queue[0].command().path == "database/x" && request.pending());
    assert(get_file_attributes(request, "x", attributes) == FileAdmission.invalid);
    root.finish(0);
    assert(request.pending() && Log.seen == "");
    deliver(MonoTime());
    assert(!request.pending() && Log.seen == "s" && attributes.size == "database/x".length);

    assert(get_file_attributes(request, "/data/", attributes) == FileAdmission.accepted);
    assert(data.queue[0].command().path.length == 0);
    data.finish(0);
    deliver(MonoTime());

    assert(rename_file(request, "a", "data/b") == FileAdmission.unsupported);
    assert(rename_file(request, "data/a", "data/b") == FileAdmission.unsupported);
    assert(format_filesystem(request, "data/x") == FileAdmission.invalid);
    FileVolumeInfo info;
    assert(get_volume_info(request, "x", info) == FileAdmission.unsupported);

    Log.length = 0;
    root.queued = 0;
    File file;
    ubyte[4] buffer;
    FileRequest first, second, third;
    first.callback = second.callback = third.callback = &Log.note;
    first.user_data = cast(void*)'1';
    second.user_data = cast(void*)'2';
    third.user_data = cast(void*)'3';
    assert(open(first, file, "state", FileOpenMode.ReadExisting) == FileAdmission.accepted);
    assert(read(second, file, buffer[]) == FileAdmission.invalid);
    assert(open(second, file, "state", FileOpenMode.ReadExisting) == FileAdmission.invalid);
    assert(get_file_attributes(second, "a", attributes) == FileAdmission.accepted);
    assert(get_file_attributes(third, "b", attributes) == FileAdmission.accepted);
    root.finish(2);
    root.finish(0);
    deliver(MonoTime());
    assert(Log.seen == "13" && second.pending() && file.is_open() && file._handle.fd == 7);
    root.finish(1);
    deliver(MonoTime());
    assert(Log.seen == "132");

    assert(read(first, file, buffer[]) == FileAdmission.accepted);
    assert(close(second, file) == FileAdmission.busy);
    assert(format_filesystem(third, "/") == FileAdmission.busy);
    assert(!unmount_filesystem(""));
    root.finish(3, Result.success, 4);
    deliver(MonoTime());
    assert(first.bytes == 4);
    assert(format_filesystem(third, "/") == FileAdmission.busy);
    assert(close(second, file) == FileAdmission.accepted);
    root.finish(4, InternalResult.failed);
    deliver(MonoTime());
    assert(!file.is_open() && second.result.failed);

    assert(format_filesystem(third, "") == FileAdmission.accepted);
    assert(get_file_attributes(first, "x", attributes) == FileAdmission.busy);
    assert(open(first, file, "x", FileOpenMode.Write) == FileAdmission.busy);
    data.queued = 0;
    assert(get_file_attributes(first, "data/x", attributes) == FileAdmission.accepted);
    data.finish(0);
    root.finish(5);
    deliver(MonoTime());
    assert(open(first, file, "x", FileOpenMode.Write) == FileAdmission.accepted);
    root.finish(6, InternalResult.failed);
    deliver(MonoTime());
    assert(!file.is_open());

    Log.length = 0;
    root.queued = 0;
    root.inline = true;
    Log.resubmit = &first;
    assert(get_file_attributes(first, "once", attributes) == FileAdmission.accepted);
    assert(Log.seen == "" && first.pending());
    deliver(MonoTime());
    assert(Log.seen == "1" && first.pending() && root.queue[1].command().path == "again");
    deliver(MonoTime());
    assert(Log.seen == "11" && !first.pending());

    static void awaiting(void* context) nothrow @nogc
    {
        auto attributes = cast(FileAttributes*)context;
        FileRequest request;
        assert(await_file(request, (ref FileRequest r) => get_file_attributes(r, "/data/abc", *attributes)) == FileAdmission.accepted);
        assert(!request.pending() && request.result && attributes.size == 3);
        assert(await_file(request, (ref FileRequest r) => get_file_attributes(r, "a//b", *attributes)) == FileAdmission.invalid);
    }
    import urt.fibre : Fibre;
    data.inline = true;
    data.queued = 0;
    auto fibre = Fibre(&awaiting, null, &attributes);
    fibre.resume();
    assert(fibre.is_finished() && !_pending_head && !_pending_tail);

    assert(unmount_filesystem("/data") && data.stopped);
    assert(unmount_filesystem("/") && root.stopped);
    assert(!unmount_filesystem("/"));
    assert(get_file_attributes(first, "x", attributes) == FileAdmission.unmounted);
}
