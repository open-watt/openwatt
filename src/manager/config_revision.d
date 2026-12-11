module manager.config_revision;

version (fs):

import urt.algorithm : qsort;
import urt.array : Array;
import urt.conv : parse_int_fast;
import urt.crc : calculate_crc, Algorithm;
import urt.hash : fnv1a;
import urt.log;
import urt.mem;
import urt.result;
import urt.string;
import urt.string.format : concat;

import manager.fs;
import manager.secret : secure_zero;

nothrow @nogc:


alias RevisionValidator = bool function(const(char)[]) nothrow @nogc;
alias RevisionCompletion = void delegate(ref ConfigRevisions job) nothrow @nogc;

alias Produce = bool delegate(ref MutableString!0 bytes) nothrow @nogc;
alias Loaded = void delegate(Result result, const(char)[] data) nothrow @nogc;
// Follows every save and erase; it runs inside save() when nothing reaches the disk (identical bytes, a refused produce, no memory).
alias Saved = void delegate(Result result) nothrow @nogc;

// Numbered revisions of `path` behind one queue shared by every blob; produce runs as the write starts, so earlier saves coalesce.
struct Persisted
{
nothrow @nogc:
    @disable this(this);

    const(char)[] path;
    Produce produce;
    Saved saved;
    RevisionValidator validate;
    bool secret;

    // Success without data means there is nothing stored. Writes wait for the load, and a load that fails refuses them.
    void load(Loaded loaded)
    {
        assert(!_loaded);
        _loaded = loaded;
        enqueue(this);
    }

    void save()
    {
        _dirty = true;
        _erase = false;
        enqueue(this);
    }

    void erase()
    {
        _dirty = false;
        _erase = true;
        enqueue(this);
    }

    bool unsaved() const
        => _dirty || _writing;

    Result result() const
        => _result;

    int revision() const
        => _revision;

private:
    Result _result;
    uint _hash;
    int _revision;
    bool _queued;
    bool _dirty;
    bool _erase;
    bool _writing;
    bool _unreadable;
    bool _legacy;
    bool _known;
    Persisted* _next;
    Loaded _loaded;
}

// From here every save is refused and only erases reach the disk, for a reset that ends in a reboot.
void refuse_saves()
{
    g_erasing = true;
}

struct ConfigRevisions
{
nothrow @nogc:
    @disable this(this);

    RevisionCompletion callback;

    char[] data;
    int revision;

    bool pending() const
        => _op != Op.idle;

    Result result() const
        => _result;

private:
    enum Op : ubyte { idle, load, save, newest, erase }
    enum Step : ubyte { open, read, close, load, retire, write, commit, discard, prune, remove }

    FileTransfer _transfer;
    FileRequest _request;
    Directory _directory;
    DirEntry _entry;
    Array!int _revisions;
    const(char)[] _base;
    const(char)[] _source;
    const(char)[] _path;
    RevisionValidator _validate;
    size_t _index;
    Result _result;
    char[path_capacity] _buffer = void;
    char[path_capacity] _destination = void;
    char[revision_footer_size] _footer = void;
    Op _op;
    Step _step;
    bool _rollback;
    bool _listed;

    void advance(ref FileRequest request)
    {
        step(this, request.result);
    }

    void transferred(ref FileTransfer transfer)
    {
        transfer_step(this, transfer.result);
    }
}

enum max_revision_base = path_capacity - ".2147483647.tmp".length;

// The base, at most max_revision_base long, is borrowed until the callback. Success without data means no usable revision; an error leaves every revision in place.
void load_config_revision(ref ConfigRevisions job, const(char)[] base, RevisionValidator validate = null, bool rollback = false)
    => begin(job, ConfigRevisions.Op.load, base, null, validate, rollback);

// The base and data are borrowed until the callback.
void save_config_revision(ref ConfigRevisions job, const(char)[] base, const(char)[] data)
    => begin(job, ConfigRevisions.Op.save, base, data);

void newest_config_revision(ref ConfigRevisions job, const(char)[] base)
    => begin(job, ConfigRevisions.Op.newest, base);

void erase_config_revisions(ref ConfigRevisions job, const(char)[] base)
    => begin(job, ConfigRevisions.Op.erase, base);


private:

alias Op = ConfigRevisions.Op;
alias Step = ConfigRevisions.Step;

enum revision_footer_size = 18;
enum retained_config_revisions = 5;
enum retained_checksum_revisions = 2;
enum path_capacity = 256;

static immutable string[3] erase_suffixes = [ "", ".tmp", ".bad" ];

void begin(ref ConfigRevisions job, Op op, const(char)[] base, const(char)[] data = null, RevisionValidator validate = null, bool rollback = false)
{
    assert(!job.pending() && base.length <= max_revision_base);
    job._source = data;
    job._validate = validate;
    job._rollback = rollback;
    job._base = base;
    job._op = op;
    job._result = Result.success;
    job._listed = false;
    job.data = null;
    job.revision = 0;
    job._request.callback = &job.advance;
    job._transfer.callback = &job.transferred;
    list(job);
}

bool checksum(ref const ConfigRevisions job)
    => (file_caps(job._base) & FileCaps.rename) == 0;

void list(ref ConfigRevisions job)
{
    job._revisions.clear();
    job._step = Step.open;
    open(job._request, job._directory, parent_path(job._base), checksum(job));
}

void step(ref ConfigRevisions job, Result result)
{
    final switch (job._step)
    {
        case Step.open:
            if (!result)
                return missing(result) ? listed(job) : list_failed(job, result);
            job._step = Step.read;
            return read(job._request, job._directory, job._entry);
        case Step.read:
            if (!result || job._request.at_end)
            {
                job._result = result;
                job._step = Step.close;
                return close(job._request, job._directory);
            }
            collect(job);
            return read(job._request, job._directory, job._entry);
        case Step.close:
            if (job._result)
                job._result = result;
            if (!job._result)
                return list_failed(job, job._result);
            qsort!((a, b) => a > b)(job._revisions[]);
            return listed(job);
        case Step.retire:
            if (!result)
            {
                log_error("config", "cannot retire revision '", job._path, "'");
                return finish(job, result);
            }
            log_warning("config", "retired revision '", job._path, "'; trying an older revision");
            ++job._index;
            return next_load(job);
        case Step.commit:
            if (!result)
            {
                job._result = result;
                return discard(job);
            }
            job._listed = true;
            return list(job);
        case Step.discard:
            return finish(job, job._result);
        case Step.prune:
            if (!result)
                log_warning("config", "could not prune revision '", job._path, "'");
            ++job._index;
            return next_prune(job);
        case Step.remove:
            if (job._result && !result && !missing(result))
                job._result = result;
            ++job._index;
            return next_remove(job);
        case Step.load:
        case Step.write:
            assert(false);
    }
}

void transfer_step(ref ConfigRevisions job, Result result)
{
    if (job._step == Step.write)
    {
        if (!result)
        {
            job._result = result;
            return discard(job);
        }
        if (checksum(job))
            return start_prune(job, retained_checksum_revisions - 1);
        job._step = Step.commit;
        return rename_file(job._request, job._path, concat(job._destination[], job._path[0 .. $ - 4]));
    }
    if (!result)
    {
        if (missing(result))
        {
            ++job._index;
            return next_load(job);
        }
        log_error("config", "cannot read revision '", job._path, "'");
        return finish(job, result);
    }
    char[] text = cast(char[])job._transfer.data;
    job._transfer.data = null;
    if (!valid_revision(text) || (job._validate && !job._validate(text[0 .. $ - revision_footer_size])) || job._rollback)
    {
        free(text);
        job._rollback = false;
        job._step = Step.retire;
        if (checksum(job))
            return delete_file(job._request, job._path);
        return rename_file(job._request, job._path, concat(job._destination[], job._path, ".bad"));
    }
    log_info("config", "loaded revision '", job._path, "'");
    job.data = text;
    job.revision = job._revisions[job._index];
    if (!checksum(job))
        return finish(job, Result.success);
    job._index += retained_checksum_revisions;
    next_prune(job);
}

void listed(ref ConfigRevisions job)
{
    final switch (job._op)
    {
        case Op.idle:
            assert(false);
        case Op.newest:
            if (!job._revisions.empty)
                job.revision = job._revisions[0];
            return finish(job, Result.success);
        case Op.load:
            job._index = 0;
            return next_load(job);
        case Op.erase:
            job._index = 0;
            return next_remove(job);
        case Op.save:
            if (job._listed)
                return start_prune(job, retained_config_revisions);
            if (!job._revisions.empty && job._revisions[0] == int.max)
                return finish(job, InternalResult.failed);
            job.revision = job._revisions.empty ? 1 : job._revisions[0] + 1;
            job._path = concat(job._buffer[], job._base, '.', job.revision, checksum(job) ? "" : ".tmp");
            revision_footer(job._source, job._footer);
            job._step = Step.write;
            return save_file(job._transfer, job._path, job._source, job._footer[]);
    }
}

void next_load(ref ConfigRevisions job)
{
    if (job._index == job._revisions.length)
        return finish(job, Result.success);
    job._path = concat(job._buffer[], job._base, '.', job._revisions[job._index]);
    job._step = Step.load;
    load_file(job._transfer, job._path);
}

void start_prune(ref ConfigRevisions job, size_t keep)
{
    job._index = keep;
    next_prune(job);
}

void next_prune(ref ConfigRevisions job)
{
    if (job._index >= job._revisions.length)
        return finish(job, Result.success);
    job._path = concat(job._buffer[], job._base, '.', job._revisions[job._index]);
    job._step = Step.prune;
    delete_file(job._request, job._path);
}

void next_remove(ref ConfigRevisions job)
{
    if (job._index == job._revisions.length * erase_suffixes.length)
        return finish(job, job._result);
    size_t i = job._index;
    job._path = concat(job._buffer[], job._base, '.', job._revisions[i / erase_suffixes.length], erase_suffixes[i % erase_suffixes.length]);
    job._step = Step.remove;
    delete_file(job._request, job._path);
}

void discard(ref ConfigRevisions job)
{
    job._step = Step.discard;
    delete_file(job._request, job._path);
}

void list_failed(ref ConfigRevisions job, Result result)
{
    if (!job._listed)
        return finish(job, result);
    log_warning("config", "could not list '", job._base, "' to prune it");
    finish(job, Result.success);
}

void finish(ref ConfigRevisions job, Result result)
{
    job._op = Op.idle;
    job._result = result;
    if (!result && job.data)
    {
        free(job.data);
        job.data = null;
    }
    if (job.callback)
        job.callback(job);
}

struct Persister
{
nothrow @nogc:
    ConfigRevisions revisions;
    FileTransfer file;
    FileRequest request;
    MutableString!0 bytes;
    uint hash;

    void loaded(ref ConfigRevisions io)
    {
        g_head._legacy = false;
        if (io.result && !io.data)
        {
            file.callback = &legacy_loaded;
            return load_file(file, g_head.path);
        }
        char[] data = io.data;
        io.data = null;
        finish_load(io.result, data);
    }

    void legacy_loaded(ref FileTransfer io)
    {
        Persisted* p = g_head;
        char[] data = cast(char[])io.data;
        io.data = null;
        p._legacy = !!io.result;
        if (data && p.validate && !p.validate(data))
        {
            log_warning("config", "ignoring invalid '", p.path, "'");
            release(*p, data);
            data = null;
        }
        finish_load(io.result || missing(io.result) ? Result.success : io.result, data);
    }

    void written(ref ConfigRevisions io)
    {
        Persisted* p = g_head;
        release_bytes(*p);
        if (io.result)
        {
            p._hash = hash;
            p._known = true;
            p._revision = io.revision;
            if (p._legacy)
                return remove_base();
        }
        finish(io.result);
    }

    void erased(ref ConfigRevisions io)
    {
        if (!io.result)
            return finish(io.result);
        g_head._unreadable = false;
        remove_base();
    }

    void removed(ref FileRequest request)
    {
        g_head._legacy = !request.result && !missing(request.result);
        finish(g_head._legacy ? request.result : Result.success);
    }

    void remove_base()
    {
        request.callback = &removed;
        delete_file(request, g_head.path);
    }

    void finish_load(Result result, char[] data)
    {
        g_busy = false;
        settle_load(result, data);
        run();
    }

    void finish(Result result)
    {
        g_busy = false;
        settle(result);
        run();
    }
}

__gshared Persister* g_persister;
__gshared Persisted* g_head;
__gshared Persisted* g_tail;
__gshared bool g_busy;
__gshared bool g_erasing;
__gshared bool g_running;

void enqueue(ref Persisted p)
{
    if (p._queued)
        return;
    append(p);
    run();
}

void append(ref Persisted p)
{
    p._queued = true;
    p._next = null;
    if (g_tail)
        g_tail._next = &p;
    else
        g_head = &p;
    g_tail = &p;
}

Persisted* dequeue()
{
    Persisted* p = g_head;
    g_head = p._next;
    if (!g_head)
        g_tail = null;
    p._queued = false;
    if (p._loaded || p._erase || p._dirty)
        append(*p);
    return p;
}

void run()
{
    if (g_running)
        return;
    g_running = true;
    while (!g_busy && g_head)
    {
        Persisted* p = g_head;
        if (!g_persister && (g_persister = alloc!Persister()) is null)
        {
            log_error("config", "out of memory persisting '", p.path, "'");
            if (p._loaded)
                settle_load(InternalResult.no_memory, null);
            else
            {
                p._erase = p._dirty = false;
                settle(InternalResult.no_memory);
            }
            continue;
        }
        if (p._loaded)
        {
            g_busy = true;
            g_persister.revisions.callback = &g_persister.loaded;
            load_config_revision(g_persister.revisions, p.path, p.validate);
            break;
        }
        if (p._erase)
        {
            p._erase = p._known = false;
            g_busy = true;
            g_persister.revisions.callback = &g_persister.erased;
            erase_config_revisions(g_persister.revisions, p.path);
            break;
        }
        p._dirty = false;
        if (g_erasing || p._unreadable || !p.produce(g_persister.bytes))
        {
            release_bytes(*p);
            settle(InternalResult.failed);
            continue;
        }
        // Not a CRC: data that ends in its own CRC always yields the same one.
        g_persister.hash = fnv1a(cast(const(ubyte)[])g_persister.bytes[]);
        if (p._known && p._hash == g_persister.hash)
        {
            release_bytes(*p);
            settle(Result.success);
            continue;
        }
        p._writing = g_busy = true;
        g_persister.revisions.callback = &g_persister.written;
        save_config_revision(g_persister.revisions, p.path, g_persister.bytes[]);
        break;
    }
    g_running = false;
    if (!g_head && g_persister)
    {
        free(g_persister);
        g_persister = null;
    }
}

void settle_load(Result result, char[] data)
{
    Persisted* p = g_head;
    Loaded loaded = p._loaded;
    p._loaded = null;
    p._unreadable = !result;
    dequeue();
    const(char)[] content = data && !p._legacy ? data[0 .. $ - revision_footer_size] : data;
    if (data && !p._legacy)
    {
        p._hash = fnv1a(cast(const(ubyte)[])content);
        p._known = true;
    }
    bool secret = p.secret;
    loaded(result, content);
    if (secret)
        secure_zero(cast(ubyte[])data);
    free(data);
}

void settle(Result result)
{
    Persisted* p = dequeue();
    p._writing = false;
    p._result = result;
    if (p.saved)
        p.saved(result);
}

void release(ref const Persisted p, char[] data)
{
    if (p.secret)
        secure_zero(cast(ubyte[])data);
    free(data);
}

void release_bytes(ref const Persisted p)
{
    if (p.secret)
        secure_zero(cast(ubyte[])g_persister.bytes[]);
    g_persister.bytes.clear();
}

void collect(ref ConfigRevisions job)
{
    const(char)[] filename = job._base;
    foreach_reverse (i, c; job._base)
        if (c == '/' || c == '\\')
        {
            filename = job._base[i + 1 .. $];
            break;
        }
    const(char)[] name = job._entry.name;
    if (job._entry.is_directory || !name.startsWith(filename) || name.length <= filename.length || name[filename.length] != '.')
        return;
    const(char)[] suffix = name[filename.length + 1 .. $];
    bool incomplete = job._op == Op.erase || (job._op == Op.save && !job._listed && !checksum(job));
    if (incomplete && (suffix.endsWith(".tmp") || suffix.endsWith(".bad")))
        suffix = suffix[0 .. $ - 4];
    int number;
    if (revision_number(suffix, number))
        job._revisions ~= number;
}

const(char)[] parent_path(const(char)[] path)
{
    foreach_reverse (i, c; path)
        if (c == '/' || c == '\\')
            return i ? path[0 .. i] : path[0 .. 1];
    return ".";
}

bool revision_number(const(char)[] text, out int number) pure
{
    if (text.empty || text[0] < '1' || text[0] > '9')
        return false;
    bool success;
    number = text.parse_int_fast(success);
    return success && text.empty;
}

void revision_footer(const(char)[] data, ref char[revision_footer_size] footer) pure
{
    import urt.string.ascii : hex_digits;
    footer[0 .. 9] = "\n# crc32=";
    uint crc = calculate_crc!(Algorithm.crc32_iso_hdlc)(data);
    foreach (i; 0 .. 8)
        footer[9 + i] = hex_digits[(crc >> ((7 - i) * 4)) & 15];
    footer[17] = '\n';
}

bool valid_revision(const(char)[] data) pure
{
    char[revision_footer_size] footer;
    if (data.length < footer.length)
        return false;
    revision_footer(data[0 .. $ - footer.length], footer);
    return data[$ - footer.length .. $] == footer[];
}

unittest
{
    int number;
    assert(revision_number("1", number) && number == 1);
    assert(revision_number("2147483647", number) && number == int.max);
    foreach (invalid; [ "", "0", "01", "1.tmp", "1.bad", "-1", "+1", "1.0", "1e2", "2147483648", "9999999999" ])
        assert(!revision_number(invalid, number));
    char[revision_footer_size] footer;
    revision_footer("hello", footer);
    MutableString!0 data;
    data.append("hello", footer[]);
    assert(valid_revision(data[]));
    assert(!valid_revision(data[0 .. $ - 1]));
    assert(!valid_revision("jello\n# crc32=3610a686\n"));

    version (Embedded) {}
    else
    {
        import urt.file : host_create_directory = create_directory, host_remove_directory = remove_directory;
        import driver.fs.host : host_backend;

        enum root = "config_revision_test.tmp";
        enum base = "owr/state";

        assert(host_create_directory(root));
        assert(mount_filesystem("owr", host_backend(root)));

        ConfigRevisions job;
        FileTransfer file;
        FileRequest request;
        FileAttributes attributes;
        void wait()
        {
            process_file_completions(() => !job.pending && !file.pending && !request.pending);
        }
        bool exists(const(char)[] path)
        {
            get_file_attributes(request, path, attributes);
            wait();
            return !!request.result;
        }
        void save(const(char)[] data, int expect)
        {
            save_config_revision(job, base, data);
            wait();
            assert(job.result && job.revision == expect);
        }
        const(char)[] load(bool rollback = false)
        {
            load_config_revision(job, base, null, rollback);
            wait();
            assert(job.result);
            return job.data;
        }

        save_file(file, base, "unnumbered");
        wait();
        assert(load() is null);
        delete_file(request, base);
        wait();
        save("first", 1);
        save("second", 2);
        newest_config_revision(job, base);
        wait();
        assert(job.revision == 2);
        assert(load(true).startsWith("first\n") && job.revision == 1);
        free(job.data);
        assert(exists("owr/state.2.bad"));
        save("third", 3);
        save_file(file, "owr/state.3", "partial");
        wait();
        assert(load().startsWith("first\n"));
        free(job.data);
        assert(exists("owr/state.3.bad"));
        assert(load(true) is null);
        assert(exists("owr/state.1.bad"));
        save_config_revision(job, base, "kept");
        wait();
        assert(job.result);
        assert(load().startsWith("kept\n"));
        free(job.data);
        erase_config_revisions(job, base);
        wait();
        assert(job.result && !exists("owr/state.1.bad") && !exists("owr/state.3.bad"));

        static struct Owner
        {
            const(char)[] text;
            MutableString!0 got;
            Result loaded;
            uint produced;
            uint saves;
        nothrow @nogc:
            bool produce(ref MutableString!0 bytes)
            {
                ++produced;
                bytes.append(text);
                return true;
            }

            void read(Result result, const(char)[] data)
            {
                loaded = result;
                got.clear();
                got.append(data);
            }

            void saved(Result)
            {
                ++saves;
            }
        }
        Owner owner;
        Persisted blob, other;
        blob.path = other.path = "owr/blob";
        blob.produce = &owner.produce;
        blob.saved = &owner.saved;
        void settle()
        {
            process_file_completions(() => !blob._queued && !other._queued);
        }

        save_file(file, "owr/blob", "legacy");
        wait();
        blob.load(&owner.read);
        owner.text = "one";
        blob.save();
        blob.save();
        settle();
        assert(owner.loaded && owner.got[] == "legacy");
        assert(owner.produced == 1 && owner.saves == 1 && blob.result && blob.revision == 1 && !exists("owr/blob"));
        blob.save();
        settle();
        assert(owner.produced == 2 && owner.saves == 2 && blob.result && !exists("owr/blob.2"));
        owner.text = "two";
        blob.save();
        settle();
        assert(blob.revision == 2);
        other.load(&owner.read);
        settle();
        assert(owner.loaded && owner.got[] == "two");
        blob.erase();
        settle();
        assert(owner.saves == 4 && blob.result && !exists("owr/blob.1") && !exists("owr/blob.2"));
        other.load(&owner.read);
        settle();
        assert(owner.loaded && owner.got.length == 0);

        assert(unmount_filesystem("owr"));
        assert(host_remove_directory(root));
    }
}
