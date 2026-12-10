module manager.config_revision;

version (fs):

import urt.algorithm : qsort;
import urt.array : Array;
import urt.conv : parse_int_fast;
import urt.crc : calculate_crc, Algorithm;
import urt.log;
import urt.mem;
import urt.result;
import urt.string;
import urt.string.format : concat;

import manager.fs;

nothrow @nogc:


alias RevisionValidator = bool function(const(char)[]) nothrow @nogc;
alias RevisionCompletion = void function(ref ConfigRevisions job) nothrow @nogc;

bool checksum_commit(const(char)[] path, bool replace_existing = false)
    => (file_caps(path) & (replace_existing ? FileCaps.atomic_replace : FileCaps.rename)) == 0;

// One operation on the numbered revisions of one base path at a time.
struct ConfigRevisions
{
nothrow @nogc:
    @disable this(this);

    RevisionCompletion callback;
    void* user_data;

    // A load's text, the caller's to free; null when no revision is usable.
    char[] data;
    // The revision loaded, saved or newest; 0 when there is none.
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
}

// The base is borrowed until the callback. Success without data means no usable revision; an error leaves every revision in place.
Result load_config_revision(ref ConfigRevisions job, const(char)[] base, RevisionValidator validate = null, bool rollback = false)
    => begin(job, ConfigRevisions.Op.load, base, null, validate, rollback);

// The base and data are borrowed until the callback.
Result save_config_revision(ref ConfigRevisions job, const(char)[] base, const(char)[] data)
    => begin(job, ConfigRevisions.Op.save, base, data);

Result newest_config_revision(ref ConfigRevisions job, const(char)[] base)
    => begin(job, ConfigRevisions.Op.newest, base);

Result erase_config_revisions(ref ConfigRevisions job, const(char)[] base)
    => begin(job, ConfigRevisions.Op.erase, base);


private:

alias Op = ConfigRevisions.Op;
alias Step = ConfigRevisions.Step;

enum revision_footer_size = 18;
enum retained_config_revisions = 5;
enum retained_checksum_revisions = 2;
enum path_capacity = 256;
enum max_base_length = path_capacity - ".2147483647.tmp".length;

static immutable string[3] erase_suffixes = [ "", ".tmp", ".bad" ];

Result begin(ref ConfigRevisions job, Op op, const(char)[] base, const(char)[] data = null, RevisionValidator validate = null, bool rollback = false)
{
    if (job.pending() || base.length > max_base_length)
        return InternalResult.invalid_parameter;
    job._source = data;
    job._validate = validate;
    job._rollback = rollback;
    job._base = base;
    job._op = op;
    job._result = Result.success;
    job._listed = false;
    job.data = null;
    job.revision = 0;
    job._request.callback = &advance;
    job._request.user_data = &job;
    job._transfer.callback = &transferred;
    job._transfer.user_data = &job;
    Result listed = list(job);
    if (listed != Result.success)
        job._op = Op.idle;
    return listed;
}

bool checksum(ref const ConfigRevisions job)
    => checksum_commit(job._base);

Result list(ref ConfigRevisions job)
{
    job._revisions.clear();
    job._step = Step.open;
    return open(job._request, job._directory, parent_path(job._base), checksum(job));
}

void advance(ref FileRequest request)
{
    step(*cast(ConfigRevisions*)request.user_data, request.result);
}

void transferred(ref FileTransfer transfer)
{
    transfer_step(*cast(ConfigRevisions*)transfer.user_data, transfer.result);
}

void step(ref ConfigRevisions job, Result result)
{
    final switch (job._step)
    {
        case Step.open:
            if (!result)
                return missing(result) ? listed(job) : list_failed(job, result);
            return submit(job, Step.read, read(job._request, job._directory, job._entry));
        case Step.read:
            if (!result || job._request.at_end)
            {
                job._result = result;
                return submit(job, Step.close, close(job._request, job._directory));
            }
            collect(job);
            return submit(job, Step.read, read(job._request, job._directory, job._entry));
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
                return submit(job, Step.discard, delete_file(job._request, job._path));
            }
            job._listed = true;
            return submit(job, Step.open, list(job));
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
            return submit(job, Step.discard, delete_file(job._request, job._path));
        }
        if (checksum(job))
            return start_prune(job, retained_checksum_revisions - 1);
        const(char)[] committed = concat(job._destination[], job._path[0 .. $ - 4]);
        return submit(job, Step.commit, rename_file(job._request, job._path, committed));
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
    if (!valid_revision(text) || (job._validate && !job._validate(text)) || job._rollback)
    {
        free(text);
        job._rollback = false;
        if (checksum(job))
            return submit(job, Step.retire, delete_file(job._request, job._path));
        return submit(job, Step.retire, rename_file(job._request, job._path, concat(job._destination[], job._path, ".bad")));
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
            return submit(job, Step.write, save_file(job._transfer, job._path, job._source, job._footer[]));
    }
}

void next_load(ref ConfigRevisions job)
{
    if (job._index == job._revisions.length)
        return finish(job, Result.success);
    job._path = concat(job._buffer[], job._base, '.', job._revisions[job._index]);
    submit(job, Step.load, load_file(job._transfer, job._path));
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
    submit(job, Step.prune, delete_file(job._request, job._path));
}

void next_remove(ref ConfigRevisions job)
{
    if (job._index == job._revisions.length * erase_suffixes.length)
        return finish(job, job._result);
    size_t i = job._index;
    job._path = concat(job._buffer[], job._base, '.', job._revisions[i / erase_suffixes.length], erase_suffixes[i % erase_suffixes.length]);
    submit(job, Step.remove, delete_file(job._request, job._path));
}

void submit(ref ConfigRevisions job, Step next, Result submitted)
{
    job._step = next;
    if (submitted == Result.success)
        return;
    if (next == Step.load || next == Step.write)
        transfer_step(job, submitted);
    else
        step(job, submitted);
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
            assert(get_file_attributes(request, path, attributes) == Result.success);
            wait();
            return !!request.result;
        }
        void save(const(char)[] data, int expect)
        {
            assert(save_config_revision(job, base, data) == Result.success);
            wait();
            assert(job.result && job.revision == expect);
        }
        const(char)[] load(bool rollback = false)
        {
            assert(load_config_revision(job, base, null, rollback) == Result.success);
            wait();
            assert(job.result);
            return job.data;
        }

        assert(save_file(file, base, "unnumbered") == Result.success);
        wait();
        assert(load() is null);
        assert(delete_file(request, base) == Result.success);
        wait();
        save("first", 1);
        save("second", 2);
        assert(newest_config_revision(job, base) == Result.success);
        wait();
        assert(job.revision == 2);
        assert(load(true).startsWith("first\n") && job.revision == 1);
        free(job.data);
        assert(exists("owr/state.2.bad"));
        save("third", 3);
        assert(save_file(file, "owr/state.3", "partial") == Result.success);
        wait();
        assert(load().startsWith("first\n"));
        free(job.data);
        assert(exists("owr/state.3.bad"));
        assert(load(true) is null);
        assert(exists("owr/state.1.bad"));
        assert(save_config_revision(job, base, "kept") == Result.success);
        assert(save_config_revision(job, base, "rejected") == InternalResult.invalid_parameter);
        wait();
        assert(job.result);
        assert(load().startsWith("kept\n"));
        free(job.data);
        assert(erase_config_revisions(job, base) == Result.success);
        wait();
        assert(job.result && !exists("owr/state.1.bad") && !exists("owr/state.3.bad"));

        assert(unmount_filesystem("owr"));
        assert(host_remove_directory(root));
    }
}
