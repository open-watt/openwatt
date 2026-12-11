module manager.fs;

version (fs):

import urt.atomic : MemoryOrder, atomicLoad, atomicStore;
import urt.file : FileResult, file_result;
import urt.log : log_warning;
import urt.mem : alloc, free;
public import urt.result : InternalResult, Result;
import urt.string : String, make_string;
import urt.time : MonoTime;

import manager : EventPriority, register_doorbell, ring;
import manager.plugin : DeclareStaticModule;

public import driver.fs : DirEntry, FileAttributeFlag, FileAttributes, FileBackend, FileCaps, FileOpenFlags, FileOpenMode;
version (Tiny) {} else
    public import driver.fs : find_file_backend;
import driver.fs : drive_file_workers, root_file_backend, seek_cur, seek_set;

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
alias FileJobFn = Result function(ref FileJob fs, void* arg) nothrow @nogc;

struct FileVolumeInfo
{
    const(char)[] name;
    ulong total;
    ulong used;
    int backend_error;
    uint open_handles;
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

    const(void)[] unwritten() const
        => _command.data[_bytes .. $];

    // Exactly once per submission, from any context but an ISR.
    void complete(Result result)
    {
        _result = result;
        atomicStore!(MemoryOrder.release)(_done, true);
        ring(_doorbell);
    }

private:
    FileJobFn _fn;
    void* _arg;
    Mount* _mount;
    FileRequest* _next;
    FileHandle* _handle;
    Result _result;
    size_t _bytes;
    Command _command;
    shared bool _done;
    bool _end;
    bool _queued;
}

// Runs fn on the worker of the mount that holds `path`, then the callback on the main loop; a refusal completes the same way.
// fn reaches that mount alone, synchronously, and must not log or touch main-loop state.
void run_file_job(ref FileRequest request, const(char)[] path, FileJobFn fn, void* arg)
{
    Mount* mount;
    Result routed = resolve(path, mount);
    post(request, mount, fn, arg, routed);
}

// As above, on the mount of a file a job opened.
void run_file_job(ref FileRequest request, ref File file, FileJobFn fn, void* arg)
    => post(request, file._handle._mount, fn, arg, file._handle._mount ? Result.success : InternalResult.invalid_parameter);

// The mount must have FileCaps.format; the backend formats on its own time.
void format_filesystem(ref FileRequest request, const(char)[] mount_point)
{
    Mount* mount;
    Result routed = resolve(mount_point, mount);
    if (routed && mount_point.length)
        routed = InternalResult.invalid_parameter;
    else if (routed && !(mount.backend.ops.caps & FileCaps.format))
        routed = InternalResult.unsupported;
    else if (routed && (mount.handles || mount.in_flight))
        routed = file_busy;
    post(request, mount, null, null, routed);
    if (routed)
        mount.formatting = true;
}

// Boot only, and never from a completion: returns once no request is pending. progress runs after each completion.
void wait_for_files(void function() nothrow @nogc progress = null)
{
    while (_pending_head)
    {
        uint before = _delivered;
        drive_file_workers();
        deliver(MonoTime());
        if (progress && _delivered != before)
            progress();
    }
}

// Synchronous calls on one mount, for a FileJobFn; paths are full paths below that mount.
struct FileJob
{
nothrow @nogc:
    @disable this(this);

    FileCaps caps() const
        => _mount.backend.ops.caps;

    bool holds(const(char)[] path)
        => local(path);

    Result open(ref File file, const(char)[] path, FileOpenMode mode, FileOpenFlags flags = FileOpenFlags.None)
    {
        if (!local(path))
            return InternalResult.invalid_parameter;
        Result result = _mount.backend.ops.open(_mount.backend.context, file._handle, path, mode, flags);
        if (result)
            hold(file._handle);
        return result;
    }

    Result close(ref File file)
    {
        drop(file._handle);
        return _mount.backend.ops.close(_mount.backend.context, file._handle);
    }

    Result read(ref File file, void[] buffer, out size_t bytes)
        => _mount.backend.ops.read(_mount.backend.context, file._handle, buffer, bytes);

    Result write(ref File file, const(void)[] data)
    {
        while (data.length)
        {
            size_t bytes;
            Result result = _mount.backend.ops.write(_mount.backend.context, file._handle, data, bytes);
            if (!result || !bytes)
                return result ? InternalResult.failed : result;
            data = data[bytes .. $];
        }
        return Result.success;
    }

    Result seek(ref File file, long offset, int whence, out ulong position)
        => _mount.backend.ops.seek(_mount.backend.context, file._handle, offset, whence, position);

    Result write_at(ref File file, const(void)[] data, ulong offset)
    {
        ulong restore, position;
        Result result = seek(file, 0, seek_cur, restore);
        if (result)
            result = seek(file, offset, seek_set, position);
        if (!result)
            return result;
        result = write(file, data);
        seek(file, restore, seek_set, position);
        return result;
    }

    Result size(ref File file, out ulong size)
        => _mount.backend.ops.size(_mount.backend.context, file._handle, size);

    Result flush(ref File file)
        => _mount.backend.ops.flush(_mount.backend.context, file._handle);

    Result stat(const(char)[] path, ref FileAttributes attributes)
        => local(path) ? _mount.backend.ops.stat(_mount.backend.context, path, attributes) : InternalResult.invalid_parameter;

    Result remove(const(char)[] path, bool directory = false)
        => local(path) ? _mount.backend.ops.remove(_mount.backend.context, path, directory) : InternalResult.invalid_parameter;

    // An existing destination is replaced where the mount has FileCaps.atomic_replace, and refused elsewhere.
    Result rename(const(char)[] source, const(char)[] destination)
    {
        if (!(caps & FileCaps.rename) || !local(destination))
            return InternalResult.unsupported;
        if (!local(source))
            return InternalResult.invalid_parameter;
        return _mount.backend.ops.rename(_mount.backend.context, source, destination);
    }

    Result create_directory(const(char)[] path)
        => local(path) ? _mount.backend.ops.create_directory(_mount.backend.context, path) : InternalResult.invalid_parameter;

    // for_create lets a flat mount list a prefix before its first file exists.
    Result open(ref Directory directory, const(char)[] path, bool for_create = false)
    {
        if (!local(path))
            return InternalResult.invalid_parameter;
        Result result = _mount.backend.ops.open_directory(_mount.backend.context, directory._handle, path, for_create);
        if (result)
            hold(directory._handle);
        return result;
    }

    // The entry's name lives until the next read or the close.
    Result read(ref Directory directory, ref DirEntry entry, out bool end)
        => _mount.backend.ops.read_directory(_mount.backend.context, directory._handle, entry, end);

    void close(ref Directory directory)
    {
        drop(directory._handle);
        _mount.backend.ops.close_directory(_mount.backend.context, directory._handle);
    }

    Result info(ref FileVolumeInfo volume)
    {
        volume.open_handles = _mount.handles;
        return caps & FileCaps.volume_info ? _mount.backend.ops.info(_mount.backend.context, volume) : InternalResult.unsupported;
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
    FileRequest* _request;

    bool local(ref const(char)[] path)
    {
        Mount* mount;
        return resolve(path, mount) && mount is _mount;
    }

    void hold(ref FileHandle handle)
    {
        handle._mount = _mount;
        ++_mount.handles;
    }

    void drop(ref FileHandle handle)
    {
        handle._mount = null;
        --_mount.handles;
    }
}

void perform_request(ref FileRequest request)
{
    Mount* mount = request._mount;
    if (!request._fn)
        return mount.backend.ops.format(mount.backend.context, request);
    FileJob fs = FileJob(mount, &request);
    request.complete(request._fn(fs, request._arg));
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

// One operation per request, for a caller that holds a file open across requests. Paths, buffers, outputs and the handle are borrowed until the callback.
void open(ref FileRequest request, ref File file, const(char)[] path, FileOpenMode mode, FileOpenFlags flags = FileOpenFlags.None)
{
    Command* c = stage(request, CommandKind.open, &file._handle, path);
    c.mode = mode;
    c.flags = flags;
    run_file_job(request, path, &perform_command, null);
}

void close(ref FileRequest request, ref File file)
    => on_handle(request, CommandKind.close, file._handle);

void read(ref FileRequest request, ref File file, void[] buffer)
{
    request._command.buffer = buffer;
    on_handle(request, CommandKind.read, file._handle);
}

void read_at(ref FileRequest request, ref File file, void[] buffer, ulong offset)
{
    request._command.buffer = buffer;
    request._command.offset = offset;
    on_handle(request, CommandKind.read_at, file._handle);
}

void write(ref FileRequest request, ref File file, const(void)[] data)
{
    request._command.data = data;
    on_handle(request, CommandKind.write, file._handle);
}

void write_at(ref FileRequest request, ref File file, const(void)[] data, ulong offset)
{
    request._command.data = data;
    request._command.offset = offset;
    on_handle(request, CommandKind.write_at, file._handle);
}

void get_size(ref FileRequest request, ref File file, ref ulong size)
{
    request._command.value = &size;
    on_handle(request, CommandKind.get_size, file._handle);
}

void set_size(ref FileRequest request, ref File file, ulong size)
{
    request._command.offset = size;
    on_handle(request, CommandKind.set_size, file._handle);
}

void get_pos(ref FileRequest request, ref File file, ref ulong position)
{
    request._command.value = &position;
    on_handle(request, CommandKind.get_pos, file._handle);
}

void set_pos(ref FileRequest request, ref File file, ulong position)
{
    request._command.offset = position;
    on_handle(request, CommandKind.set_pos, file._handle);
}

void flush(ref FileRequest request, ref File file)
    => on_handle(request, CommandKind.flush, file._handle);

void get_file_attributes(ref FileRequest request, const(char)[] path, ref FileAttributes attributes)
{
    stage(request, CommandKind.stat, null, path).attributes = &attributes;
    run_file_job(request, path, &perform_command, null);
}

void rename_file(ref FileRequest request, const(char)[] source, const(char)[] destination)
{
    stage(request, CommandKind.rename, null, source).destination = destination;
    run_file_job(request, source, &perform_command, null);
}

void delete_file(ref FileRequest request, const(char)[] path)
{
    stage(request, CommandKind.remove, null, path);
    run_file_job(request, path, &perform_command, null);
}

void create_directory(ref FileRequest request, const(char)[] path)
{
    stage(request, CommandKind.create_directory, null, path);
    run_file_job(request, path, &perform_command, null);
}

void remove_directory(ref FileRequest request, const(char)[] path)
{
    stage(request, CommandKind.remove_directory, null, path);
    run_file_job(request, path, &perform_command, null);
}

void open(ref FileRequest request, ref Directory directory, const(char)[] path, bool for_create = false)
{
    stage(request, for_create ? CommandKind.open_directory_for_create : CommandKind.open_directory, &directory._handle, path);
    run_file_job(request, path, &perform_command, null);
}

void read(ref FileRequest request, ref Directory directory, ref DirEntry entry)
{
    request._command.entry = &entry;
    on_handle(request, CommandKind.read_directory, directory._handle);
}

void close(ref FileRequest request, ref Directory directory)
    => on_handle(request, CommandKind.close_directory, directory._handle);

void get_volume_info(ref FileRequest request, const(char)[] path, ref FileVolumeInfo info)
{
    stage(request, CommandKind.volume_info, null, path).volume = &info;
    run_file_job(request, path, &perform_command, null);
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
        if (m.in_flight || m.handles)
            return false;
        stop(m);
        return true;
    }
    return false;
}

FileCaps file_caps(const(char)[] path)
{
    Mount* mount;
    return resolve(path, mount) ? mount.backend.ops.caps : FileCaps.none;
}

bool mounted(const(char)[] path)
{
    Mount* mount;
    return !!resolve(path, mount);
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

enum CommandKind : ubyte
{
    open, close, read, read_at, write, write_at, get_size, set_size, get_pos, set_pos, flush,
    stat, rename, remove, create_directory, remove_directory,
    open_directory, open_directory_for_create, read_directory, close_directory, volume_info,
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

struct Mount
{
nothrow @nogc:
    String prefix;
    FileBackend backend;
    ushort in_flight;
    ushort handles;
    bool formatting;

    pragma(inline, false)
    bool clashes(const(char)[] other, FileBackend other_backend) const
        => prefix[] == other || (backend.ops is other_backend.ops && backend.context is other_backend.context);
}

__gshared Mount[4] _mounts;
__gshared FileRequest* _pending_head;
__gshared FileRequest* _pending_tail;
__gshared uint _delivered;
__gshared ubyte _doorbell = ubyte.max;

void post(ref FileRequest request, Mount* mount, FileJobFn fn, void* arg, Result routed)
{
    assert(!request._queued);
    if (routed && mount.formatting)
        routed = file_busy;
    if (_doorbell == ubyte.max)
        _doorbell = register_doorbell(&deliver, EventPriority.control);
    request._fn = fn;
    request._arg = arg;
    request._mount = null;
    request._next = null;
    request._handle = null;
    request._queued = true;
    atomicStore!(MemoryOrder.relaxed)(request._done, false);
    if (_pending_tail)
        _pending_tail._next = &request;
    else
        _pending_head = &request;
    _pending_tail = &request;
    if (!routed)
        return request.complete(routed);
    ++mount.in_flight;
    request._mount = mount;
    mount.backend.ops.execute(mount.backend.context, request);
}

Command* stage(ref FileRequest request, CommandKind kind, FileHandle* handle, const(char)[] path = null)
{
    Command* c = &request._command;
    c.kind = kind;
    c.handle = handle;
    c.path = path;
    return c;
}

void on_handle(ref FileRequest request, CommandKind kind, ref FileHandle handle)
{
    stage(request, kind, &handle);
    Result routed = !handle._mount ? InternalResult.invalid_parameter : handle._busy ? file_busy : Result.success;
    post(request, handle._mount, &perform_command, null, routed);
    if (routed)
    {
        handle._busy = true;
        request._handle = &handle;
    }
}

Result perform_command(ref FileJob fs, void*)
{
    FileRequest* request = fs._request;
    Command* c = &request._command;
    File* file = cast(File*)c.handle;
    Directory* directory = cast(Directory*)c.handle;
    ulong position;
    final switch (c.kind)
    {
        case CommandKind.open:
            return fs.open(*file, c.path, c.mode, c.flags);
        case CommandKind.close:
            return fs.close(*file);
        case CommandKind.read:
            return fs.read(*file, c.buffer, request._bytes);
        case CommandKind.write:
            return fs._mount.backend.ops.write(fs._mount.backend.context, *c.handle, c.data, request._bytes);
        case CommandKind.read_at:
        case CommandKind.write_at:
        {
            ulong restore;
            Result result = fs.seek(*file, 0, seek_cur, restore);
            if (result)
                result = fs.seek(*file, c.offset, seek_set, position);
            if (!result)
                return result;
            if (c.kind == CommandKind.read_at)
                result = fs.read(*file, c.buffer, request._bytes);
            else
                result = fs._mount.backend.ops.write(fs._mount.backend.context, *c.handle, c.data, request._bytes);
            fs.seek(*file, restore, seek_set, position);
            return result;
        }
        case CommandKind.get_size:
            return fs.size(*file, *c.value);
        case CommandKind.set_size:
            return fs._mount.backend.ops.set_size(fs._mount.backend.context, *c.handle, c.offset);
        case CommandKind.get_pos:
            return fs.seek(*file, 0, seek_cur, *c.value);
        case CommandKind.set_pos:
            return fs.seek(*file, c.offset, seek_set, position);
        case CommandKind.flush:
            return fs.flush(*file);
        case CommandKind.stat:
            return fs.stat(c.path, *c.attributes);
        case CommandKind.rename:
            return fs.rename(c.path, c.destination);
        case CommandKind.remove:
            return fs.remove(c.path);
        case CommandKind.remove_directory:
            return fs.remove(c.path, true);
        case CommandKind.create_directory:
            return fs.create_directory(c.path);
        case CommandKind.open_directory:
        case CommandKind.open_directory_for_create:
            return fs.open(*directory, c.path, c.kind == CommandKind.open_directory_for_create);
        case CommandKind.read_directory:
            return fs.read(*directory, *c.entry, request._end);
        case CommandKind.close_directory:
            fs.close(*directory);
            return Result.success;
        case CommandKind.volume_info:
            return fs.info(*c.volume);
    }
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
            ++_delivered;
            if (request._mount)
            {
                --request._mount.in_flight;
                if (!request._fn)
                    request._mount.formatting = false;
            }
            if (request._handle)
                request._handle._busy = false;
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

    __gshared size_t backend_high_water;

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

        if (backend_high_water)
            writeln("fs stack: ", label, ": backend ", backend_high_water);
        assert(backend_high_water + 2048 < backend_probe_span);
        backend_high_water = 0;
    }
}


unittest
{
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
                perform_request(request);
        }

        static void stop(void* context)
        {
            (cast(Fake*)context).stopped = true;
        }

        static Result stat(void*, const(char)[] path, ref FileAttributes attributes)
        {
            attributes.size = path.length;
            return Result.success;
        }

        static Result rename(void*, const(char)[], const(char)[])
            => Result.success;
    }

    static immutable FileBackendOps rich = { execute: &Fake.execute, stop: &Fake.stop, stat: &Fake.stat, rename: &Fake.rename, caps: cast(FileCaps)(FileCaps.rename | FileCaps.format) };
    static immutable FileBackendOps plain = { execute: &Fake.execute, stop: &Fake.stop, stat: &Fake.stat };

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
    assert(request.pending() && root.queued == 1 && data.queued == 0);
    perform_request(*root.queue[0]);
    assert(request.pending() && Log.seen == "");
    deliver(MonoTime());
    assert(!request.pending() && Log.seen == "s" && attributes.size == "database/x".length);

    get_file_attributes(request, "/data/", attributes);
    assert(data.queued == 1);
    perform_request(*data.queue[0]);
    deliver(MonoTime());
    assert(attributes.size == 0);

    rename_file(request, "a", "data/b");
    perform_request(*root.queue[1]);
    assert(settled(request) == InternalResult.unsupported);
    rename_file(request, "data/a", "data/b");
    perform_request(*data.queue[1]);
    assert(settled(request) == InternalResult.unsupported);
    format_filesystem(request, "data/x");
    assert(settled(request) == InternalResult.invalid_parameter);
    format_filesystem(request, "data");
    assert(settled(request) == InternalResult.unsupported);

    root.queued = 0;
    FileRequest first, second, third;
    first.callback = &one.note;
    second.callback = &two.note;
    third.callback = &three.note;
    Log.length = 0;
    get_file_attributes(first, "a", attributes);
    get_file_attributes(second, "b", attributes);
    get_file_attributes(third, "c", attributes);
    assert(!unmount_filesystem(""));
    perform_request(*root.queue[2]);
    perform_request(*root.queue[0]);
    deliver(MonoTime());
    assert(Log.seen == "13" && second.pending());
    perform_request(*root.queue[1]);
    deliver(MonoTime());
    assert(Log.seen == "132");

    Log.length = 0;
    root.queued = 0;
    root.inline = true;
    one.resubmit = true;
    get_file_attributes(first, "once", attributes);
    deliver(MonoTime());
    assert(Log.seen == "1" && first.pending());
    deliver(MonoTime());
    assert(Log.seen == "11" && !first.pending());

    assert(unmount_filesystem("/data") && data.stopped);
    assert(unmount_filesystem("/") && root.stopped);
    assert(!unmount_filesystem("/"));
    get_file_attributes(first, "x", attributes);
    assert(settled(first) == not_mounted);
}
