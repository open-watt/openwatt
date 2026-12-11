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
        => _request.pending;

    Result result() const
        => _result;

private:
    enum Op : ubyte { load, save, newest, erase }

    FileRequest _request;
    const(char)[] _base;
    const(char)[] _source;
    RevisionValidator _validate;
    Result _result;
    char[path_capacity] _path = void;
    char[path_capacity] _destination = void;
    char[revision_footer_size] _footer = void;
    Op _op;
    bool _rollback;
    bool _plain;

    void done(ref FileRequest request)
    {
        _result = request.result;
        if (_op == Op.load && data)
        {
            bool plain = revision == 0;
            if (_validate && !_validate(plain ? data : data[0 .. $ - revision_footer_size]))
            {
                free(data);
                data = null;
                if (plain)
                    log_warning("config", "ignoring invalid '", _base, "'");
                else
                {
                    log_warning("config", "retiring invalid revision ", revision, " of '", _base, "'");
                    _rollback = true;
                    return start(this);
                }
            }
            else if (!plain)
                log_info("config", "loaded revision ", revision, " of '", _base, "'");
        }
        if (callback)
            callback(this);
    }
}

enum max_revision_base = path_capacity - ".2147483647.tmp".length;

// The base, at most max_revision_base long, is borrowed until the callback. Success without data means no usable revision; an error leaves every revision in place. A plain load falls back to the unnumbered base, delivered as revision 0 without a footer.
void load_config_revision(ref ConfigRevisions job, const(char)[] base, RevisionValidator validate = null, bool rollback = false, bool plain = false)
    => begin(job, ConfigRevisions.Op.load, base, null, validate, rollback, plain);

// The base and data are borrowed until the callback. A plain save or erase also removes the unnumbered base.
void save_config_revision(ref ConfigRevisions job, const(char)[] base, const(char)[] data, bool plain = false)
    => begin(job, ConfigRevisions.Op.save, base, data, null, false, plain);

void newest_config_revision(ref ConfigRevisions job, const(char)[] base)
    => begin(job, ConfigRevisions.Op.newest, base);

void erase_config_revisions(ref ConfigRevisions job, const(char)[] base, bool plain = false)
    => begin(job, ConfigRevisions.Op.erase, base, null, null, false, plain);


private:

alias Op = ConfigRevisions.Op;

enum revision_footer_size = 18;
enum retained_config_revisions = 5;
enum retained_checksum_revisions = 2;
enum path_capacity = 256;

static immutable string[3] erase_suffixes = [ "", ".tmp", ".bad" ];

void begin(ref ConfigRevisions job, Op op, const(char)[] base, const(char)[] data = null, RevisionValidator validate = null, bool rollback = false, bool plain = false)
{
    assert(!job.pending() && base.length <= max_revision_base);
    job._source = data;
    job._validate = validate;
    job._rollback = rollback;
    job._plain = plain;
    job._base = base;
    job._op = op;
    job._request.callback = &job.done;
    start(job);
}

void start(ref ConfigRevisions job)
{
    job.data = null;
    job.revision = 0;
    run_file_job(job._request, job._base, &work, &job);
}

Result work(ref FileJob fs, void* arg)
{
    ConfigRevisions* job = cast(ConfigRevisions*)arg;
    const(char)[] base = job._base;
    bool checksum = !(fs.caps & FileCaps.rename);
    Array!int revisions;
    Result result = list(fs, base, checksum, job._op == Op.erase || (job._op == Op.save && !checksum), revisions);
    if (!result)
        return result;
    final switch (job._op)
    {
        case Op.newest:
            if (!revisions.empty)
                job.revision = revisions[0];
            return Result.success;

        case Op.load:
            foreach (n; revisions[])
            {
                const(char)[] path = concat(job._path[], base, '.', n);
                void[] bytes;
                result = fs.load(path, bytes);
                if (!result)
                {
                    if (missing(result))
                        continue;
                    return result;
                }
                char[] text = cast(char[])bytes;
                if (!valid_revision(text) || job._rollback)
                {
                    free(text);
                    job._rollback = false;
                    result = checksum ? fs.remove(path) : fs.rename(path, concat(job._destination[], path, ".bad"));
                    if (!result)
                        return result;
                    continue;
                }
                job.data = text;
                job.revision = n;
                return Result.success;
            }
            if (!job._plain)
                return Result.success;
            void[] bytes;
            result = fs.load(base, bytes);
            job.data = cast(char[])bytes;
            return result || missing(result) ? Result.success : result;

        case Op.save:
            if (!revisions.empty && revisions[0] == int.max)
                return InternalResult.failed;
            job.revision = revisions.empty ? 1 : revisions[0] + 1;
            const(char)[] path = concat(job._path[], base, '.', job.revision, checksum ? "" : ".tmp");
            revision_footer(job._source, job._footer);
            result = fs.save(path, job._source, job._footer[]);
            if (result && !checksum)
                result = fs.rename(path, concat(job._destination[], path[0 .. $ - 4]));
            if (!result)
            {
                fs.remove(path);
                return result;
            }
            size_t keep = (checksum ? retained_checksum_revisions : retained_config_revisions) - 1;
            prune(fs, job, revisions[keep < revisions.length ? keep : $ .. $]);
            return job._plain ? remove(fs, base) : Result.success;

        case Op.erase:
            foreach (n; revisions[])
                foreach (suffix; erase_suffixes)
                {
                    result = remove(fs, concat(job._path[], base, '.', n, suffix));
                    if (!result)
                        return result;
                }
            return job._plain ? remove(fs, base) : Result.success;
    }
}

Result list(ref FileJob fs, const(char)[] base, bool checksum, bool incomplete, ref Array!int revisions)
{
    Directory directory;
    Result result = fs.open(directory, parent_path(base), checksum);
    if (!result)
        return missing(result) ? Result.success : result;
    const(char)[] filename = base;
    foreach_reverse (i, c; base)
        if (c == '/' || c == '\\')
        {
            filename = base[i + 1 .. $];
            break;
        }
    DirEntry entry;
    bool end;
    for (;;)
    {
        result = fs.read(directory, entry, end);
        if (!result || end)
            break;
        const(char)[] name = entry.name;
        if (entry.is_directory || name.length <= filename.length || name[0 .. filename.length] != filename || name[filename.length] != '.')
            continue;
        const(char)[] suffix = name[filename.length + 1 .. $];
        if (incomplete && (suffix.endsWith(".tmp") || suffix.endsWith(".bad")))
            suffix = suffix[0 .. $ - 4];
        int number;
        if (revision_number(suffix, number))
            revisions ~= number;
    }
    Result closed = fs.close(directory);
    qsort!((a, b) => a > b)(revisions[]);
    return result ? closed : result;
}

void prune(ref FileJob fs, ConfigRevisions* job, const(int)[] old)
{
    foreach (n; old)
        fs.remove(concat(job._path[], job._base, '.', n));
}

Result remove(ref FileJob fs, const(char)[] path)
{
    Result result = fs.remove(path);
    return result || missing(result) ? Result.success : result;
}

struct Persister
{
nothrow @nogc:
    ConfigRevisions revisions;
    MutableString!0 bytes;
    uint hash;

    void loaded(ref ConfigRevisions io)
    {
        char[] data = io.data;
        io.data = null;
        g_busy = false;
        settle_load(io.result, data, io.revision);
        run();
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
            p._legacy = false;
        }
        finish(io.result);
    }

    void erased(ref ConfigRevisions io)
    {
        if (io.result)
            g_head._unreadable = g_head._legacy = false;
        finish(io.result);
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
                settle_load(InternalResult.no_memory, null, 0);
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
            load_config_revision(g_persister.revisions, p.path, p.validate, false, true);
            break;
        }
        if (p._erase)
        {
            p._erase = p._known = false;
            g_busy = true;
            g_persister.revisions.callback = &g_persister.erased;
            erase_config_revisions(g_persister.revisions, p.path, true);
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
        save_config_revision(g_persister.revisions, p.path, g_persister.bytes[], p._legacy);
        break;
    }
    g_running = false;
    if (!g_head && g_persister)
    {
        free(g_persister);
        g_persister = null;
    }
}

void settle_load(Result result, char[] data, int revision)
{
    Persisted* p = g_head;
    Loaded loaded = p._loaded;
    p._loaded = null;
    p._unreadable = !result;
    p._legacy = data && !revision;
    dequeue();
    const(char)[] content = data && revision ? data[0 .. $ - revision_footer_size] : data;
    if (data && revision)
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

void release_bytes(ref const Persisted p)
{
    if (p.secret)
        secure_zero(cast(ubyte[])g_persister.bytes[]);
    g_persister.bytes.clear();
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
