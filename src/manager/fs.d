module manager.fs;

version (fs):

import urt.atomic : MemoryOrder, atomicLoad, atomicStore;
import urt.file : FileResult, file_result;
import urt.log : log_error, log_warning;
import urt.mem : alloc, free;
public import urt.result : InternalResult, Result;
import urt.string : String, make_string;
import urt.time : MonoTime;

import manager : EventPriority, register_doorbell, ring;
import manager.plugin : DeclareStaticModule;

public import driver.fs : DirEntry, FileAttributeFlag, FileAttributes, FileBackend, FileCaps, FileOpenFlags, FileOpenMode;
version (Tiny) {} else
    public import driver.fs : find_file_backend;

import driver.fs : root_file_backend;

version (Windows)
    import urt.internal.sys.windows.winerror : ERROR_BUSY, ERROR_FILE_NOT_FOUND, ERROR_NOT_READY;
else
    import urt.internal.stdc.errno : EBUSY, ENODEV, ENOENT;

nothrow @nogc:


version (Windows)
{
    enum Result not_found = Result(ERROR_FILE_NOT_FOUND);
    enum Result file_busy = Result(ERROR_BUSY);
    enum Result not_mounted = Result(ERROR_NOT_READY);
}
else
{
    enum Result not_found = Result(ENOENT);
    enum Result file_busy = Result(EBUSY);
    enum Result not_mounted = Result(ENODEV);
}

bool missing(Result result)
    => result.system_code == not_found.system_code || file_result(result) == FileResult.NotFound;

alias FileCompletion = void delegate(ref FileRequest request) nothrow @nogc;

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

// Paths, buffers, outputs and the handle are borrowed until the callback, which every submission gets.
void open(ref FileRequest request, ref File file, const(char)[] path, FileOpenMode mode, FileOpenFlags flags = FileOpenFlags.None)
{
    Command* c = stage(request, CommandKind.open, &file._handle, path);
    c.mode = mode;
    c.flags = flags;
    submit(request);
}

void close(ref FileRequest request, ref File file)
{
    stage(request, CommandKind.close, &file._handle);
    submit(request);
}

void read(ref FileRequest request, ref File file, void[] buffer)
{
    stage(request, CommandKind.read, &file._handle).buffer = buffer;
    submit(request);
}

void read_at(ref FileRequest request, ref File file, void[] buffer, ulong offset)
{
    Command* c = stage(request, CommandKind.read_at, &file._handle);
    c.buffer = buffer;
    c.offset = offset;
    submit(request);
}

void write(ref FileRequest request, ref File file, const(void)[] data)
{
    stage(request, CommandKind.write, &file._handle).data = data;
    submit(request);
}

void write_at(ref FileRequest request, ref File file, const(void)[] data, ulong offset)
{
    Command* c = stage(request, CommandKind.write_at, &file._handle);
    c.data = data;
    c.offset = offset;
    submit(request);
}

void get_size(ref FileRequest request, ref File file, ref ulong size)
{
    stage(request, CommandKind.get_size, &file._handle).value = &size;
    submit(request);
}

void set_size(ref FileRequest request, ref File file, ulong size)
{
    stage(request, CommandKind.set_size, &file._handle).offset = size;
    submit(request);
}

void get_pos(ref FileRequest request, ref File file, ref ulong position)
{
    stage(request, CommandKind.get_pos, &file._handle).value = &position;
    submit(request);
}

void set_pos(ref FileRequest request, ref File file, ulong position)
{
    stage(request, CommandKind.set_pos, &file._handle).offset = position;
    submit(request);
}

void flush(ref FileRequest request, ref File file)
{
    stage(request, CommandKind.flush, &file._handle);
    submit(request);
}

void get_file_attributes(ref FileRequest request, const(char)[] path, ref FileAttributes attributes)
{
    stage(request, CommandKind.stat, null, path).attributes = &attributes;
    submit(request);
}

// An existing destination is replaced where the mount has FileCaps.atomic_replace, and refused elsewhere.
void rename_file(ref FileRequest request, const(char)[] source, const(char)[] destination)
{
    stage(request, CommandKind.rename, null, source).destination = destination;
    submit(request);
}

void delete_file(ref FileRequest request, const(char)[] path)
{
    stage(request, CommandKind.remove, null, path);
    submit(request);
}

void create_directory(ref FileRequest request, const(char)[] path)
{
    stage(request, CommandKind.create_directory, null, path);
    submit(request);
}

void remove_directory(ref FileRequest request, const(char)[] path)
{
    stage(request, CommandKind.remove_directory, null, path);
    submit(request);
}

// for_create lets a flat mount list a prefix before its first file exists.
void open(ref FileRequest request, ref Directory directory, const(char)[] path, bool for_create = false)
{
    stage(request, for_create ? CommandKind.open_directory_for_create : CommandKind.open_directory, &directory._handle, path);
    submit(request);
}

// The entry's name lives until the next read or the close.
void read(ref FileRequest request, ref Directory directory, ref DirEntry entry)
{
    stage(request, CommandKind.read_directory, &directory._handle).entry = &entry;
    submit(request);
}

void close(ref FileRequest request, ref Directory directory)
{
    stage(request, CommandKind.close_directory, &directory._handle);
    submit(request);
}

void format_filesystem(ref FileRequest request, const(char)[] mount_point)
{
    stage(request, CommandKind.format, null, mount_point);
    submit(request);
}

void get_volume_info(ref FileRequest request, const(char)[] path, ref FileVolumeInfo info)
{
    stage(request, CommandKind.volume_info, null, path).volume = &info;
    submit(request);
}

alias FileTransferCompletion = void delegate(ref FileTransfer transfer) nothrow @nogc;

struct FileTransfer
{
nothrow @nogc:
    @disable this(this);

    FileTransferCompletion callback;

    // A load's bytes, the caller's to free once the callback has run.
    void[] data;

    bool pending() const
        => _request.pending;

    Result result() const
        => _request.result;

private:
    FileRequest _request;
    const(char)[] _path;
    const(void)[] _source;
    const(void)[] _tail;
    FileOpenMode _mode;
    bool _load;

    void begin(const(char)[] path)
    {
        assert(!pending());
        _path = path;
        _request.callback = &done;
        run_file_job(_request, path, &transfer, &this);
    }

    void done(ref FileRequest)
    {
        if (callback)
            callback(this);
    }

    static Result transfer(ref FileJob fs, void* arg)
    {
        FileTransfer* t = cast(FileTransfer*)arg;
        return t._load ? fs.load(t._path, t.data) : fs.save(t._path, t._source, t._tail, t._mode);
    }
}

// The path, a save's data and tail are borrowed until the callback.
void load_file(ref FileTransfer transfer, const(char)[] path)
{
    transfer.data = null;
    transfer._load = true;
    transfer.begin(path);
}

void save_file(ref FileTransfer transfer, const(char)[] path, const(void)[] data, const(void)[] tail = null, FileOpenMode mode = FileOpenMode.WriteTruncate)
{
    transfer._source = data;
    transfer._tail = tail;
    transfer._mode = mode;
    transfer._load = false;
    transfer.begin(path);
}

alias FileJobFn = Result function(ref FileJob fs, void* arg) nothrow @nogc;

// Runs fn on the worker of the mount that holds `path`; it reaches only that mount, synchronously, and must not log or touch main-loop state.
void run_file_job(ref FileRequest request, const(char)[] path, FileJobFn fn, void* arg)
{
    Command* c = stage(request, CommandKind.job, null, path);
    c.job = fn;
    c.arg = arg;
    submit(request);
}

// As above, on the mount of an open file.
void run_file_job(ref FileRequest request, ref File file, FileJobFn fn, void* arg)
{
    Command* c = stage(request, CommandKind.job, &file._handle);
    c.job = fn;
    c.arg = arg;
    submit(request);
}

// Synchronous calls on one mount, available only inside a FileJobFn; paths are full paths below that mount.
struct FileJob
{
nothrow @nogc:
    @disable this(this);

    FileCaps caps() const
        => _mount.backend.ops.caps;

    Result open(ref File file, const(char)[] path, FileOpenMode mode, FileOpenFlags flags = FileOpenFlags.None)
    {
        Command c;
        c.kind = CommandKind.open;
        c.mode = mode;
        c.flags = flags;
        c.handle = &file._handle;
        Result result = at(c, path);
        if (result)
            file._handle._mount = _mount;
        return result;
    }

    Result read(ref File file, void[] buffer, out size_t bytes)
    {
        Command c;
        c.kind = CommandKind.read;
        c.handle = &file._handle;
        c.buffer = buffer;
        return call(c, &bytes);
    }

    Result write(ref File file, const(void)[] data)
    {
        Command c;
        c.kind = CommandKind.write;
        c.handle = &file._handle;
        while (data.length)
        {
            size_t bytes;
            c.data = data;
            Result result = call(c, &bytes);
            if (!result || !bytes)
                return result ? InternalResult.failed : result;
            data = data[bytes .. $];
        }
        return Result.success;
    }

    Result close(ref File file)
    {
        Command c;
        c.kind = CommandKind.close;
        c.handle = &file._handle;
        file._handle._mount = null;
        return call(c);
    }

    Result write_at(ref File file, const(void)[] data, ulong offset)
    {
        Command c;
        c.kind = CommandKind.write_at;
        c.handle = &file._handle;
        c.data = data;
        c.offset = offset;
        size_t bytes;
        Result result = call(c, &bytes);
        return result && bytes != data.length ? InternalResult.failed : result;
    }

    Result info(ref FileVolumeInfo volume)
    {
        Command c;
        c.kind = CommandKind.volume_info;
        c.volume = &volume;
        return caps & FileCaps.volume_info ? call(c) : InternalResult.unsupported;
    }

    Result size(ref File file, out ulong size)
    {
        Command c;
        c.kind = CommandKind.get_size;
        c.handle = &file._handle;
        c.value = &size;
        return call(c);
    }

    Result flush(ref File file)
    {
        Command c;
        c.kind = CommandKind.flush;
        c.handle = &file._handle;
        return call(c);
    }

    Result remove(const(char)[] path)
    {
        Command c;
        c.kind = CommandKind.remove;
        return at(c, path);
    }

    Result rename(const(char)[] source, const(char)[] destination)
    {
        if (!(caps & FileCaps.rename) || !local(destination))
            return InternalResult.unsupported;
        Command c;
        c.kind = CommandKind.rename;
        c.destination = destination;
        return at(c, source);
    }

    Result open(ref Directory directory, const(char)[] path, bool for_create = false)
    {
        Command c;
        c.kind = for_create ? CommandKind.open_directory_for_create : CommandKind.open_directory;
        c.handle = &directory._handle;
        return at(c, path);
    }

    Result read(ref Directory directory, ref DirEntry entry, out bool end)
    {
        Command c;
        c.kind = CommandKind.read_directory;
        c.handle = &directory._handle;
        c.entry = &entry;
        return call(c, null, &end);
    }

    Result close(ref Directory directory)
    {
        Command c;
        c.kind = CommandKind.close_directory;
        c.handle = &directory._handle;
        return call(c);
    }

    // The caller frees data.
    Result load(const(char)[] path, out void[] data)
    {
        File file;
        Result result = open(file, path, FileOpenMode.ReadExisting);
        if (!result)
            return result;
        ulong length;
        result = size(file, length);
        if (result && (length > size_t.max || (data = alloc(cast(size_t)length)).length != length))
            result = InternalResult.no_memory;
        size_t total;
        while (result && total < data.length)
        {
            size_t bytes;
            result = read(file, data[total .. $], bytes);
            if (!bytes)
                break;
            total += bytes;
        }
        Result closed = close(file);
        if (result)
            result = closed;
        if (result)
            data = data[0 .. total];
        else
        {
            free(data);
            data = null;
        }
        return result;
    }

    Result save(const(char)[] path, const(void)[] data, const(void)[] tail = null, FileOpenMode mode = FileOpenMode.WriteTruncate)
    {
        File file;
        Result result = open(file, path, mode);
        if (!result)
            return result;
        result = write(file, data);
        if (result)
            result = write(file, tail);
        if (result)
            result = flush(file);
        Result closed = close(file);
        return result ? closed : result;
    }

private:
    Mount* _mount;

    Result at(ref Command c, const(char)[] path)
    {
        if (!local(path))
            return InternalResult.invalid_parameter;
        c.path = path;
        return call(c);
    }

    bool local(ref const(char)[] path)
        => normalise(path) && _mount.holds(path);

    Result call(ref Command c, size_t* bytes = null, bool* end = null)
    {
        size_t n;
        bool e;
        Result result = _mount.backend.ops.perform(_mount.backend.context, c, n, e);
        if (bytes)
            *bytes = n;
        if (end)
            *end = e;
        return result;
    }
}

// Worker side: runs a submitted command or job, then completes the request.
void perform_request(ref FileRequest request)
{
    Mount* mount = request._mount;
    Command* c = &request._command;
    size_t bytes;
    bool end;
    Result result;
    if (c.kind == CommandKind.job)
    {
        FileJob fs = FileJob(mount);
        result = c.job(fs, c.arg);
    }
    else
        result = mount.backend.ops.perform(mount.backend.context, *c, bytes, end);
    request.complete(result, bytes, end);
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
        else if (m.clashes(prefix, backend))
            return false;
    }
    if (!free_slot || (backend.ops.start && !backend.ops.start(backend.context)))
        return false;
    free_slot.prefix = prefix.make_string();
    // Field by field: LDC copies a struct through a pointer with byte stores on strict-alignment cores.
    free_slot.backend.context = backend.context;
    free_slot.backend.ops = backend.ops;
    return true;
}

version (Tiny) {} else
bool mount_filesystem(const(char)[] mountpoint, const(char)[] filesystem, const(char)[] region, const(char)[] path = null)
    => mount_filesystem(mountpoint, find_file_backend(filesystem, region, path));

bool unmount_filesystem(const(char)[] prefix)
{
    if (!normalise(prefix))
        return false;
    foreach (ref m; _mounts)
    {
        if (!m.backend || !m.clashes(prefix, FileBackend()))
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
    return resolve(path, mount) == Result.success ? mount.backend.ops.caps : FileCaps.none;
}

bool mounted(const(char)[] path)
{
    Mount* mount;
    return resolve(path, mount) == Result.success;
}

struct FileRequest
{
nothrow @nogc:
    @disable this(this);

    FileCompletion callback;

    bool pending() const
        => _queued;

    Result result() const
        => _result;

    size_t bytes() const
        => _bytes;

    bool at_end() const
        => _end;

    ref Command command() return
        => _command;

    // Exactly once per submission, from any context but an ISR.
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
    bool _queued;
}

enum CommandKind : ubyte
{
    open, close, read, read_at, write, write_at, get_size, set_size, get_pos, set_pos, flush,
    stat, rename, remove, create_directory, remove_directory,
    open_directory, open_directory_for_create, read_directory, close_directory,
    format, volume_info, job,
}

struct Command
{
    CommandKind kind;
    FileOpenMode mode;
    FileOpenFlags flags;
    const(char)[] path;
    FileHandle* handle;
    union
    {
        void[] buffer;
        const(void)[] data;
        const(char)[] destination;
        FileJobFn job;
    }
    union
    {
        void* arg;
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
        if (!mount_filesystem("", root_file_backend()))
            log_warning("fs", "no root filesystem; configuration falls back to the built-in defaults");
    }

    static bool busy()
        => _pending_head !is null;

    static void deinit()
    {
        foreach_reverse (ref m; _mounts)
            if (m.backend)
                stop(m);
    }
}


private:

struct Mount
{
nothrow @nogc:
    String prefix;
    FileBackend backend;
    ushort handles;
    ushort in_flight;
    bool formatting;

    // path is normalised; on a match it is cut to the part below the prefix.
    bool holds(ref const(char)[] path) const
    {
        size_t n = prefix.length;
        if (n > path.length || (n && n < path.length && path[n] != '/') || prefix[] != path[0 .. n])
            return false;
        path = n == path.length ? null : path[n ? n + 1 : 0 .. $];
        return true;
    }

    pragma(inline, false)
    bool clashes(const(char)[] other, FileBackend other_backend) const
        => prefix[] == other || (backend.ops is other_backend.ops && backend.context is other_backend.context);
}

__gshared Mount[4] _mounts;
__gshared FileRequest* _pending_head;
__gshared FileRequest* _pending_tail;
__gshared ubyte _doorbell = ubyte.max;

// Fields the kind does not read keep stale values.
pragma(inline, false)
Command* stage(ref FileRequest request, CommandKind kind, FileHandle* handle, const(char)[] path = null)
{
    assert(!request.pending());
    Command* c = &request._command;
    c.kind = kind;
    c.handle = handle;
    c.path = path;
    return c;
}

void submit(ref FileRequest request)
{
    Command* command = &request._command;
    Mount* mount;
    if (_doorbell == ubyte.max)
        _doorbell = register_doorbell(&deliver, EventPriority.control);
    request._mount = null;
    request._next = null;
    request._queued = true;
    if (_pending_tail)
        _pending_tail._next = &request;
    else
        _pending_head = &request;
    _pending_tail = &request;
    Result refused = admit(*command, mount);
    if (refused != Result.success)
        return request.complete(refused);
    if (command.kind == CommandKind.format)
        mount.formatting = true;
    else if (command.kind == CommandKind.volume_info)
        command.volume.open_handles = mount.handles;
    if (command.handle)
        command.handle._busy = true;
    ++mount.in_flight;
    request._mount = mount;
    atomicStore!(MemoryOrder.relaxed)(request._done, false);
    mount.backend.ops.execute(mount.backend.context, request);
}

Result admit(ref Command command, out Mount* mount)
{
    Result refused = route(command, mount);
    if (refused != Result.success)
        return refused;
    FileCaps needs = required_caps(command.kind);
    if ((mount.backend.ops.caps & needs) != needs)
        return InternalResult.unsupported;
    if (mount.formatting || (command.kind == CommandKind.format && (mount.handles || mount.in_flight)))
        return file_busy;
    return Result.success;
}

Result route(ref Command command, out Mount* mount)
{
    bool opens = command.kind == CommandKind.open || command.kind == CommandKind.open_directory || command.kind == CommandKind.open_directory_for_create;
    if (command.handle && !opens)
    {
        mount = command.handle._mount;
        if (!mount)
            return InternalResult.invalid_parameter;
        return command.handle._busy ? file_busy : Result.success;
    }
    if (command.handle && (command.handle._mount || command.handle._busy))
        return InternalResult.invalid_parameter;
    Result submitted = resolve(command.path, mount);
    if (submitted != Result.success)
        return submitted;
    if (command.kind == CommandKind.format && command.path.length)
        return InternalResult.invalid_parameter;
    if (command.kind == CommandKind.rename)
    {
        Mount* destination;
        submitted = resolve(command.destination, destination);
        if (submitted != Result.success)
            return submitted;
        if (destination !is mount)
            return InternalResult.unsupported;
    }
    return Result.success;
}

Result resolve(ref const(char)[] path, out Mount* mount)
{
    if (!normalise(path))
        return InternalResult.invalid_parameter;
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
        return not_mounted;
    path = best == path.length ? null : path[best ? best + 1 : 0 .. $];
    return Result.success;
}

bool normalise(ref const(char)[] path)
{
    if (path == ".")
        path = null;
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
            request._queued = false;
            if (request._mount)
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


public:

version (unittest)
{
    enum uint stack_mark = 0x5AC3A53C;
    enum size_t backend_probe_span = 32 * 1024;

    __gshared size_t[CommandKind.max + 1] backend_high_water;

    pragma(inline, false)
    size_t paint_stack(size_t span)
    {
        import core.volatile : volatileStore;
        uint here;
        size_t top = (cast(size_t)&here - 256) & ~size_t(15);
        for (size_t a = top - 4; a >= top - span; a -= 4)
            volatileStore(cast(uint*)a, stack_mark);
        return top;
    }

    pragma(inline, false)
    size_t stack_used(size_t top, size_t span, size_t origin)
    {
        import core.volatile : volatileLoad;
        size_t a = top - span;
        while (a < top && volatileLoad(cast(uint*)a) == stack_mark)
            a += 4;
        return origin - a;
    }

    void process_file_completions()
    {
        import manager : flush_doorbells;

        deliver(MonoTime());
        flush_doorbells();
    }

    void process_file_completions(scope bool delegate() nothrow @nogc done)
    {
        import urt.time : get_time, seconds;

        MonoTime deadline = get_time() + 10.seconds;
        while (!done())
        {
            assert(get_time() < deadline, "file requests did not complete");
            process_file_completions();
        }
    }

    Result run_file_request(ref FileRequest request, scope void delegate(ref FileRequest) nothrow @nogc submit)
    {
        request.callback = null;
        submit(request);
        process_file_completions(() => !request.pending);
        return request.result;
    }

    Result run_file_transfer(ref FileTransfer transfer, scope void delegate(ref FileTransfer) nothrow @nogc submit)
    {
        transfer.callback = null;
        submit(transfer);
        process_file_completions(() => !transfer.pending);
        return transfer.result;
    }

    void report_backend_stack(const(char)[] label)
    {
        import urt.io : writeln;

        size_t deepest;
        foreach (kind, used; backend_high_water)
        {
            if (!used)
                continue;
            writeln("fs stack: ", label, ": backend ", cast(CommandKind)kind, " ", used);
            deepest = used > deepest ? used : deepest;
        }
        assert(deepest + 2048 < backend_probe_span);
        backend_high_water[] = 0;
    }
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
    nothrow @nogc:
        static const(char)[] seen()
            => order[0 .. length];
    }

    static struct Tag
    {
        char id;
        bool resubmit;
        FileAttributes again;
    nothrow @nogc:
        void note(ref FileRequest request)
        {
            assert(!request.pending());
            Log.order[Log.length++] = id;
            if (resubmit)
            {
                resubmit = false;
                get_file_attributes(request, "again", again);
            }
        }
    }

    static Result settled(ref FileRequest request)
    {
        assert(request.pending());
        deliver(MonoTime());
        assert(!request.pending());
        return request.result;
    }

    Fake root, data;
    FileAttributes attributes;
    Tag single = Tag('s'), one = Tag('1'), two = Tag('2'), three = Tag('3');
    FileRequest request;
    request.callback = &single.note;

    get_file_attributes(request, "x", attributes);
    assert(settled(request) == not_mounted);
    assert(mount_filesystem("/data/", FileBackend(&data, &plain)));
    assert(!mount_filesystem("data", FileBackend(&root, &rich)));
    assert(!mount_filesystem("", FileBackend(&data, &plain)));
    assert(!mount_filesystem("a//b", FileBackend(&root, &rich)));
    get_file_attributes(request, "database/x", attributes);
    assert(settled(request) == not_mounted);
    assert(mount_filesystem("/", FileBackend(&root, &rich)));
    assert(file_caps("/database") == rich.caps && file_caps("data/x") == plain.caps && file_caps("data") == plain.caps);
    static immutable string[7] bad_paths = ["a//b", "../x", "a/./b", "a/..", "C:/x", "a\\b", "a//"];
    foreach (bad; bad_paths)
    {
        get_file_attributes(request, bad, attributes);
        assert(settled(request) == InternalResult.invalid_parameter);
    }

    Log.length = 0;
    get_file_attributes(request, "/database/x", attributes);
    assert(request.pending() && root.queued == 1 && root.queue[0].command().path == "database/x");
    root.finish(0);
    assert(request.pending() && Log.seen == "");
    deliver(MonoTime());
    assert(!request.pending() && Log.seen == "s" && attributes.size == "database/x".length);

    get_file_attributes(request, "/data/", attributes);
    assert(data.queue[0].command().path.length == 0);
    data.finish(0);
    deliver(MonoTime());

    rename_file(request, "a", "data/b");
    assert(settled(request) == InternalResult.unsupported);
    rename_file(request, "data/a", "data/b");
    assert(settled(request) == InternalResult.unsupported);
    format_filesystem(request, "data/x");
    assert(settled(request) == InternalResult.invalid_parameter);
    FileVolumeInfo info;
    get_volume_info(request, "x", info);
    assert(settled(request) == InternalResult.unsupported);

    root.queued = 0;
    File file;
    ubyte[4] buffer;
    FileRequest first, second, third;
    first.callback = &one.note;
    second.callback = &two.note;
    third.callback = &three.note;
    open(first, file, "state", FileOpenMode.ReadExisting);
    read(second, file, buffer[]);
    assert(settled(second) == InternalResult.invalid_parameter);
    open(second, file, "state", FileOpenMode.ReadExisting);
    assert(settled(second) == InternalResult.invalid_parameter);
    Log.length = 0;
    get_file_attributes(second, "a", attributes);
    get_file_attributes(third, "b", attributes);
    root.finish(2);
    root.finish(0);
    deliver(MonoTime());
    assert(Log.seen == "13" && second.pending() && file.is_open() && file._handle.fd == 7);
    root.finish(1);
    deliver(MonoTime());
    assert(Log.seen == "132");

    read(first, file, buffer[]);
    close(second, file);
    assert(settled(second) == file_busy);
    format_filesystem(third, "/");
    assert(settled(third) == file_busy);
    assert(!unmount_filesystem(""));
    root.finish(3, Result.success, 4);
    deliver(MonoTime());
    assert(first.bytes == 4);
    format_filesystem(third, "/");
    assert(settled(third) == file_busy);
    close(second, file);
    root.finish(4, InternalResult.failed);
    deliver(MonoTime());
    assert(!file.is_open() && second.result.failed);

    format_filesystem(third, "");
    get_file_attributes(first, "x", attributes);
    assert(settled(first) == file_busy);
    open(first, file, "x", FileOpenMode.Write);
    assert(settled(first) == file_busy);
    data.queued = 0;
    get_file_attributes(first, "data/x", attributes);
    deliver(MonoTime());
    data.finish(0);
    root.finish(5);
    deliver(MonoTime());
    open(first, file, "x", FileOpenMode.Write);
    root.finish(6, InternalResult.failed);
    deliver(MonoTime());
    assert(!file.is_open());

    Log.length = 0;
    root.queued = 0;
    root.inline = true;
    one.resubmit = true;
    get_file_attributes(first, "once", attributes);
    deliver(MonoTime());
    assert(Log.seen == "1" && first.pending() && root.queue[1].command().path == "again");
    deliver(MonoTime());
    assert(Log.seen == "11" && !first.pending());

    assert(unmount_filesystem("/data") && data.stopped);
    assert(unmount_filesystem("/") && root.stopped);
    assert(!unmount_filesystem("/"));
    get_file_attributes(first, "x", attributes);
    assert(settled(first) == not_mounted);
}
