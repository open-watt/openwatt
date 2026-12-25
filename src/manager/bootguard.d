module manager.bootguard;

import urt.driver.nvs;
import urt.crc;
import urt.log;
import urt.result : SizeResult;
import urt.string.format : tconcat;
import urt.time;

import manager : g_app;
import manager.features : has;

static if (has!"fs")
{
    import urt.mem : alloc, free, memcpy;

    import manager.config_revision : ConfigRevisions, RevisionCompletion, boot_state_files, checksum_commit;
    import manager.fs : FileRequest, FileTransfer, delete_file, load_file, missing, mounted, rename_file, save_file;
}

import driver.system : ResetClass, ImageId, OtaImage, reset_reason, ota_running_image, ota_accept_image, ota_previous_image, ota_revert, system_reboot;

version (Embedded) {}
else version (unittest) version = StandInReset;

version (StandInReset) {}
else
{
    import driver.system : reset_class;
    import urt.driver.reset : has_reset_record, reset_record_scratch;
}

nothrow @nogc:


enum Rung : ubyte
{
    saved,      // the newest saved revision
    startup,    // startup.conf, the deployment
    defaults,   // default.conf, the board's bring-up state
}

struct BootDecision
{
    Rung rung;
    bool retire_revision;   // the newest saved revision struck out while on trial
    bool one_shot;          // the operator's gesture: defaults for this boot only
}

enum int max_strikes = 3;
enum int gesture_count = 5;
enum Duration gesture_window = 5.seconds;
enum Duration healthy_uptime = 60.seconds;


alias BootGuardReady = void delegate() nothrow @nogc;

// Writes and deletes nothing: a crash here is not yet counted, so it would repeat for ever.
void boot_guard_read(BootGuardReady ready)
{
    static if (file_state)
    {
        _storage = mounted(boot_state_path);
        if (_storage)
        {
            _ready = ready;
            _file_io.callback = &_state_io.file_loaded;
            if (!checksum_commit(boot_state_path, true))
                return load_file(_file_io, boot_state_path);
            if (start_revision_io(&_state_io.revision_loaded))
                return read_config_revision(*_revision_io, boot_state_path, &valid_boot_state_revision);
            _ready = null;
            unreadable_state();
        }
    }
    ready();
}

BootDecision boot_guard_begin(int newest_revision, bool has_startup)
{
    _begun = true;
    _has_saved = newest_revision > 0;
    _has_startup = has_startup;
    ResetClass reset = reset_class();
    static if (has_reset_record)
    {
        ubyte[2] retained = reset_record_scratch();
        _trial = Trial(retained[0], retained[1]);
    }
    if (!read_state())
    {
        // Without a trustworthy record, existing configurations are never disposable trials.
        _state.trusted_revision = newest_revision > 0 ? newest_revision : 0;
    }
    if (trial.rung > Rung.defaults || trial.strikes >= max_strikes)
        trial = Trial.init;
    version (Embedded) {}
    else
    {
        if (reset == ResetClass.unknown)
            reset = ResetClass.deliberate;    // a plain desktop run has no supervisor and is never a crash
    }

    OtaImage image;
    _image_known = ota_running_image(image);
    if (_image_known)
    {
        if (reconcile_image(_state, image))
            trial = Trial.init;
        _accept_pending = image.pending;
    }
    _trusted = newest_revision > 0 && newest_revision <= _state.trusted_revision;

    BootDecision d;
    final switch (reset)
    {
        case ResetClass.power:
            trial = Trial.init;
            static if (file_state)
                _clean_up = true;
            if (++_state.gesture >= gesture_count)
            {
                _state.gesture = 0;
                d.one_shot = true;
                _why = "operator gesture";
            }
            break;

        case ResetClass.crash:
        case ResetClass.unknown:
            _state.gesture = 0;
            if (++trial.strikes >= max_strikes)
            {
                trial.strikes = 0;
                descend(d);
            }
            break;

        case ResetClass.deliberate:
            _state.gesture = 0;
            // Not after a crash, even once healthy: a delete that always crashes would then restart the node every minute.
            static if (file_state)
                _clean_up = trial == Trial.init;
            break;
    }
    d.rung = d.one_shot ? Rung.defaults : first_existing(cast(Rung)trial.rung);
    checkpoint();
    immutable MonoTime started = getTime() - getAppTime();
    g_app.schedule(started + gesture_window, &_timers.settled);
    g_app.schedule(started + healthy_uptime, &_timers.healthy);

    const(char)[] reason = reset_reason();
    log_info("system", "boot guard: reset ", reset_name(reset), reason ? tconcat(" (", reason, ')') : "", ", strikes ", trial.strikes, '/', max_strikes,
             ", gesture ", _state.gesture, '/', gesture_count, ", rung ", rung_name(d.rung), pending ? ", firmware on trial" : "");
    return d;
}

void boot_guard_loaded(Rung rung, int revision)
{
    _rung = rung;
    _revision = revision;
}

void boot_guard_config_saved()
{
    trial = Trial.init;
    checkpoint();
}

const(char)[] boot_guard_status()
{
    if (!_begun)
        return "--config";
    if (_why)
        return tconcat(rung_name(_rung), " (", _why, ')');
    return rung_name(_rung);
}


private:

struct Trial
{
    ubyte strikes;
    ubyte rung;
}

// Retained RAM carries the crash trial where available; only power-persistent fields go to flash.
struct BootState
{
    uint trusted_revision;
    ImageId image;
    ImageId rollback;
    ubyte gesture;
    ubyte pending;
    static if (has_reset_record)
        ubyte[2] reserved;
    else
        Trial trial;
}

__gshared BootState _state;
__gshared BootState _stored;
__gshared const(char)[] _why;
__gshared Rung _rung;
__gshared int _revision;
__gshared bool _trusted;
__gshared bool _has_saved;
__gshared bool _has_startup;
__gshared bool _begun;
__gshared bool _have_stored;
__gshared bool _image_known;
__gshared bool _accept_pending;

static if (has!"fs")
    enum file_state = boot_state_files;
else
    enum file_state = false;
static if (file_state)
{
    import manager.config_revision : read_config_revision, replace_config_revision;

    __gshared ConfigRevisions* _revision_io;
    __gshared FileTransfer _file_io;
    __gshared FileRequest _state_request;
    __gshared BootRecord _record;
    __gshared size_t _record_size;
    __gshared int _record_revision;
    __gshared BootGuardReady _ready;
    __gshared bool _storage;
    __gshared bool _persisted;
    __gshared bool _rewrite;
    __gshared bool _legacy_state;
    __gshared bool _clean_up;
}

// The retained record carries the trial where the platform has one; checkpoint() writes it back.
static if (has_reset_record)
{
    __gshared Trial _trial;
    ref Trial trial() => _trial;
}
else
    ref Trial trial() => _state.trial;

version (StandInReset)
{
    // No host keeps a reset record, so the tests supply one.
    enum bool has_reset_record = true;
    __gshared ResetClass _test_reset;
    __gshared ubyte[2] _test_scratch;

    ResetClass reset_class()
        => _test_reset;

    ubyte[2] reset_record_scratch()
        => _test_scratch;

    void reset_record_scratch(ubyte[2] value)
    {
        _test_scratch = value;
    }
}

bool pending() => _image_known && _state.pending;

Rung first_existing(Rung r)
{
    if (r == Rung.saved && !_has_saved)
        r = Rung.startup;
    if (r == Rung.startup && !_has_startup)
        r = Rung.defaults;
    return r;
}

void descend(ref BootDecision d)
{
    final switch (first_existing(cast(Rung)trial.rung))
    {
        case Rung.saved:
            if (!_trusted)
            {
                d.retire_revision = true;
                _why = max_strikes.stringof ~ " crashes on a revision still on trial";
                return;
            }
            trial.rung = Rung.startup;
            _why = max_strikes.stringof ~ " crashes on the saved configuration";
            return;

        case Rung.startup:
            trial.rung = Rung.defaults;
            _why = max_strikes.stringof ~ " crashes on startup.conf";
            return;

        case Rung.defaults:
            _why = max_strikes.stringof ~ " crashes on bring-up defaults";
            if (!pending)
                return;
            log_error("system", "boot guard: firmware crashes on bring-up defaults; reverting to the previous image");
            if (!ota_previous_image(_state.rollback) || _state.rollback == _state.image)
            {
                _state.rollback = ImageId.init;
                log_error("system", "boot guard: no previous image to revert to");
            }
            return;
    }
}

const(char)[] rung_name(Rung r)
{
    final switch (r)
    {
        case Rung.saved:    return "saved configuration";
        case Rung.startup:  return "startup.conf";
        case Rung.defaults: return "bring-up defaults";
    }
}

const(char)[] reset_name(ResetClass c)
{
    final switch (c)
    {
        case ResetClass.unknown:    return "unknown";
        case ResetClass.power:      return "power";
        case ResetClass.crash:      return "crash";
        case ResetClass.deliberate: return "deliberate";
    }
}

bool reconcile_image(ref BootState state, ref const OtaImage image)
{
    if (state.image == image.id)
        return false;
    bool reverted = state.rollback != ImageId.init && state.rollback == image.id;
    state.image = image.id;
    state.rollback = ImageId.init;
    state.pending = !reverted && image.pending;
    return true;
}

struct Timers
{
nothrow @nogc:
    void settled(MonoTime)
    {
        if (!_state.gesture)
            return;
        _state.gesture = 0;
        checkpoint();
    }

    void healthy(MonoTime)
    {
        if (_rung == Rung.saved && _revision > _state.trusted_revision)
            _state.trusted_revision = _revision;
        bool top = _rung == first_existing(Rung.saved);
        if (pending && top && _state.rollback == ImageId.init)
            _state.pending = false;
        if (!pending)
            trial.rung = Rung.saved;
        trial.strikes = 0;
        checkpoint();
        if (!top)
            log_notice("system", "boot guard: healthy on ", rung_name(_rung), pending ? "; firmware stays on trial until the top rung is healthy" : "");
    }

    void retry(MonoTime)
    {
        checkpoint();
    }
}
__gshared Timers _timers;

void checkpoint()
{
    static if (has_reset_record)
        reset_record_scratch([trial.strikes, trial.rung]);
    static if (has_nvs)
        settle_checkpoint(commit_transition());
    else static if (file_state)
    {
        if (_storage)
            write_state_file();
    }
}

void settle_checkpoint(bool committed)
{
    g_app.cancel(&_timers.retry);
    if (committed)
        return;
    log_error("system", "boot guard: recovery checkpoint failed; retrying in 5 seconds");
    g_app.schedule(getTime() + 5.seconds, &_timers.retry);
}

static if (file_state)
{
    void write_state_file()
    {
        if (_revision_io || _file_io.pending || _state_request.pending)
        {
            _rewrite = true;
            return;
        }
        _rewrite = false;
        _record = BootRecord(_state);
        if (_have_stored && _state == _stored)
            return state_written(true);
        if (!checksum_commit(boot_state_path, true))
        {
            _file_io.callback = &_state_io.file_saved;
            return save_file(_file_io, boot_state_temporary, _record.bytes);
        }
        if (!start_revision_io(&_state_io.revision_saved))
            return state_written(false);
        replace_config_revision(*_revision_io, boot_state_path, cast(const(char)[])_record.bytes, _record_revision, _clean_up);
    }

    bool start_revision_io(RevisionCompletion done)
    {
        _revision_io = alloc!ConfigRevisions();
        if (!_revision_io)
            return false;
        _revision_io.callback = done;
        return true;
    }

    void release_revision_io()
    {
        free(_revision_io);
        _revision_io = null;
    }

    void state_written(bool written)
    {
        if (written)
        {
            _stored = _record.state;
            _have_stored = true;
        }
        _persisted = written;
        settle_checkpoint(commit_transition!persisted());
        if (_rewrite)
            write_state_file();
    }

    bool persisted()
        => _persisted;

    struct StateIO
    {
    nothrow @nogc:
        void revision_saved(ref ConfigRevisions io)
        {
            bool saved = !!io.result;
            if (saved)
                _record_revision = io.revision;
            release_revision_io();
            if (!saved || !_legacy_state || !_clean_up)
                return state_written(saved);
            _state_request.callback = &legacy_state_removed;
            delete_file(_state_request, boot_state_path);
        }

        void legacy_state_removed(ref FileRequest request)
        {
            _legacy_state = !request.result && !missing(request.result);
            state_written(true);
        }

        void file_saved(ref FileTransfer io)
        {
            if (!io.result)
                return state_written(false);
            _state_request.callback = &file_committed;
            rename_file(_state_request, boot_state_temporary, boot_state_path);
        }

        void file_committed(ref FileRequest request)
        {
            state_written(!!request.result);
        }

        void revision_loaded(ref ConfigRevisions io)
        {
            bool loaded = !!io.result;
            char[] data = io.data;
            io.data = null;
            _record_revision = io.revision;
            release_revision_io();
            if (!loaded)
                unreadable_state();
            else if (!data)
                return load_file(_file_io, boot_state_path);
            else
            {
                memcpy(&_record, data.ptr, BootRecord.sizeof);
                _record_size = BootRecord.sizeof;
                free(data);
            }
            state_read();
        }

        void file_loaded(ref FileTransfer io)
        {
            if (!io.result)
            {
                if (!missing(io.result))
                    unreadable_state();
            }
            else
            {
                _record_size = io.data.length;
                if (_record_size == BootRecord.sizeof)
                    memcpy(&_record, io.data.ptr, _record_size);
                free(io.data);
                io.data = null;
                _legacy_state = checksum_commit(boot_state_path, true) && _record.valid(_record_size);
            }
            state_read();
        }
    }
    __gshared StateIO _state_io;

    void state_read()
    {
        BootGuardReady ready = _ready;
        _ready = null;
        ready();
    }
}

bool commit_transition(alias persist = write_state, alias accept = ota_accept_image, alias revert = ota_revert, alias reboot = system_reboot)()
{
    if (!persist())
        return false;
    // Slot selection and bootloader acceptance must follow the durable recovery record.
    if (_image_known && _state.rollback != ImageId.init)
    {
        if (!revert(_state.rollback))
            return false;
        reboot();
        return true;
    }
    if (_accept_pending && !accept())
        return false;
    _accept_pending = false;
    return true;
}

struct BootRecord
{
nothrow @nogc:
    uint magic = 0x3142574f; // OWB1
    BootState state;
    uint crc;

    this(ref const BootState state)
    {
        this.state = state;
        crc = calculate_crc!(Algorithm.crc32_iso_hdlc)(bytes[0 .. crc.offsetof]);
    }

    const(ubyte)[] bytes() const => (cast(const(ubyte)*)&this)[0 .. BootRecord.sizeof];

    bool valid(size_t size = BootRecord.sizeof) const
    {
        if (size != BootRecord.sizeof || magic != BootRecord.init.magic || crc != calculate_crc!(Algorithm.crc32_iso_hdlc)(bytes[0 .. crc.offsetof]))
            return false;
        if (state.trusted_revision > int.max || state.gesture >= gesture_count || state.pending > 1)
            return false;
        static if (has_reset_record)
        {
            if (state.reserved != typeof(state.reserved).init)
                return false;
        }
        else if (state.trial.strikes >= max_strikes || state.trial.rung > Rung.defaults)
            return false;
        return (!state.pending || state.image != ImageId.init) && (state.rollback == ImageId.init || (state.pending && state.rollback != state.image));
    }
}

version (LittleEndian) {}
else static assert(false, "BootRecord requires little-endian storage");
static assert(BootState.sizeof == 72 && BootState.trusted_revision.offsetof == 0 && BootState.image.offsetof == 4 && BootState.rollback.offsetof == 36);
static assert(BootState.gesture.offsetof == 68 && BootState.pending.offsetof == 69);
static assert(BootRecord.sizeof == 80 && BootRecord.state.offsetof == 4 && BootRecord.crc.offsetof == 76);

enum boot_state_path = "conf/boot.state";
enum boot_state_temporary = "conf/boot.state.tmp";

static if (file_state)
{
    bool valid_boot_state_revision(const(char)[] data)
    {
        if (data.length < BootRecord.sizeof)
            return false;
        BootRecord record = void;
        memcpy(&record, data.ptr, BootRecord.sizeof);
        return record.valid();
    }
}

bool read_state()
{
    BootRecord record;
    size_t size;
    static if (has_nvs)
    {
        Nvs nvs;
        if (!nvs_open(nvs, "openwatt", NvsOpenMode.read_only))
            return false;
        scope(exit) nvs_close(nvs);
        SizeResult r = nvs_read(nvs, "boot", (&record)[0 .. 1]);
        if (!r)
            return false;
        size = r.size;
    }
    else static if (file_state)
    {
        if (!_storage)
            return false;
        record = _record;
        size = _record_size;
    }
    else
        return false;
    if (!record.valid(size))
        return false;
    _state = _stored = record.state;
    static if (file_state)
        _have_stored = !_legacy_state;
    else
        _have_stored = true;
    return true;
}

bool write_state(alias persist = persist_state)()
{
    if (_have_stored && _state == _stored)
        return true;
    BootRecord record = BootRecord(_state);
    if (!persist(record.bytes))
        return false;
    _stored = _state;
    _have_stored = true;
    return true;
}

bool persist_state(const(ubyte)[] data)
{
    static if (has_nvs)
    {
        Nvs nvs;
        if (!nvs_open(nvs, "openwatt", NvsOpenMode.read_write))
            return false;
        scope(exit) nvs_close(nvs);
        if (!nvs_write(nvs, "boot", data) || !nvs_commit(nvs))
            return false;
    }
    else
        return false;
    return true;
}

static if (file_state)
{
    // A record that exists but cannot be read is never overwritten.
    void unreadable_state()
    {
        log_error("system", "boot guard: cannot read '", boot_state_path, "'; recovery state is not persisted this boot");
        _storage = false;
    }
}

version (unittest) static if (file_state)
package void test_crash_loop_storage()
{
    import urt.file : FileAttributes, create_directory, get_file_attributes, remove_directory, remove = delete_file;
    import driver.fs : FileBackendOps;
    import driver.fs.host : host_backend;
    import manager.fs : CommandKind, FileBackend, FileCaps, FileOpenMode, InternalResult, Result, mount_filesystem,
        process_file_completions, run_file_request, run_file_transfer, unmount_filesystem;

    enum root = "bootguard_crash_test.tmp";

    // Flat storage without rename. A crash takes every later request with it until the next boot.
    static struct Storage
    {
    static nothrow @nogc:
        __gshared FileBackend host;
        __gshared uint deletes;
        __gshared uint writes;
        __gshared bool crash_on_delete;
        __gshared bool crashed;
        __gshared bool full;

        bool start(void*)
            => host.ops.start(host.context);

        void stop(void*)
            => host.ops.stop(host.context);

        void execute(void*, ref FileRequest request)
        {
            CommandKind kind = request.command.kind;
            bool closes = kind == CommandKind.close || kind == CommandKind.close_directory;
            if (crashed && !closes)
                return request.complete(InternalResult.failed);
            if (kind == CommandKind.remove)
            {
                ++deletes;
                crashed = crash_on_delete;
                if (crashed)
                    return request.complete(InternalResult.failed);
                const(char)[] path = tconcat(root, '/', request.command.path);
                FileAttributes attributes;
                bool occupied = get_file_attributes(path, attributes) && attributes.size;
                Result removed = remove(path);
                if (removed && occupied)
                    full = false;
                return request.complete(removed);
            }
            if (kind == CommandKind.write && full)
                return request.complete(InternalResult.failed);
            writes += kind == CommandKind.open && request.command.mode != FileOpenMode.ReadExisting;
            host.ops.execute(host.context, request);
        }

        static immutable FileBackendOps ops = { execute: &execute, start: &start, stop: &stop, caps: FileCaps.directories };
    }

    static struct Ready
    {
    nothrow @nogc:
        bool set;

        void raise()
        {
            set = true;
        }
    }

    static void cancel_timers()
    {
        g_app.cancel(&_timers.settled);
        g_app.cancel(&_timers.healthy);
        g_app.cancel(&_timers.retry);
    }

    const old_state = _state;
    const old_stored = _stored;
    const old_have_stored = _have_stored;
    scope(exit)
    {
        cancel_timers();
        _state = old_state;
        _stored = old_stored;
        _have_stored = old_have_stored;
        _trial = Trial.init;
        _why = null;
        _storage = _begun = _has_saved = _has_startup = _trusted = _legacy_state = _clean_up = false;
    }

    assert(create_directory(root));
    Storage.host = host_backend(root);
    assert(mount_filesystem("conf", FileBackend(null, &Storage.ops)));
    assert(checksum_commit(boot_state_path, true));

    FileTransfer file;
    static const(char)[] revision_path(uint number)
        => number ? tconcat(boot_state_path, '.', number) : boot_state_path;
    void put(uint number, const(void)[] data)
    {
        const(char)[] path = revision_path(number);
        assert(run_file_transfer(file, (ref t) => save_file(t, path, data)));
    }
    static bool exists(uint number)
    {
        import urt.file : file_exists;
        return file_exists(tconcat(root, revision_path(number)["conf".length .. $]));
    }
    static void finish_io()
    {
        process_file_completions(() => !_revision_io && !_state_request.pending);
    }
    BootDecision boot(ResetClass reset, int newest = 1)
    {
        cancel_timers();
        Storage.crashed = false;
        Storage.deletes = Storage.writes = 0;
        _state = _stored = BootState.init;
        _trial = Trial.init;
        _why = null;
        _have_stored = _persisted = _legacy_state = _clean_up = false;
        _record_size = 0;
        _test_reset = reset;
        Ready ready;
        boot_guard_read(&ready.raise);
        process_file_completions(() => ready.set);
        assert(!Storage.deletes && !Storage.writes, "storage was changed before the boot was counted");
        assert(_storage);
        BootDecision decision = boot_guard_begin(newest, true);
        assert(_state.trusted_revision == 1, "the last good record was lost");
        finish_io();
        return decision;
    }
    static void retry()
    {
        _timers.retry(MonoTime());
        finish_io();
    }

    _test_scratch = [0, 0];
    BootState state;
    state.trusted_revision = 1;
    state.gesture = 1;
    BootRecord record = BootRecord(state);
    ConfigRevisions job;
    replace_config_revision(job, boot_state_path, cast(const(char)[])record.bytes, 0, false);
    process_file_completions(() => !job.pending);
    assert(job.result && job.revision == 1);
    put(2, "torn");

    // The store is full, every delete crashes, and each boot finds the same state to replace.
    Storage.full = Storage.crash_on_delete = true;
    boot(ResetClass.deliberate);
    assert(Storage.crashed && Storage.deletes == 1);
    foreach (uint crashes; 1 .. 10)
    {
        BootDecision decision = boot(ResetClass.crash);
        assert(decision.rung == (crashes < 3 ? Rung.saved : crashes < 6 ? Rung.startup : Rung.defaults));
        assert(_test_scratch[0] == crashes % 3);
        retry();
        assert(!Storage.crashed && !Storage.deletes, "a boot after a crash cleaned up");
        assert(!_persisted && Storage.full && exists(1) && exists(2) && !exists(6));
    }
    boot_guard_loaded(Rung.defaults, 0);
    _timers.healthy(MonoTime());
    finish_io();
    assert(!Storage.crashed && _test_scratch == [0, 0]);

    // A power-on tries the clean-up again; it costs one crash, not a loop.
    boot(ResetClass.power);
    assert(Storage.crashed && Storage.deletes == 1);
    assert(boot(ResetClass.crash).rung == Rung.saved && !Storage.crashed && _test_scratch == [1, 0]);
    boot(ResetClass.deliberate);
    assert(!Storage.deletes && _test_scratch == [1, 0]);

    // The third crash on an unproven revision clears the strikes and stays on the saved rung.
    boot(ResetClass.crash, 2);
    assert(boot(ResetClass.crash, 2).retire_revision && _test_scratch == [0, 0]);
    assert(!Storage.deletes);

    // Once deletes work, removing the stale file makes room and the retry lands.
    Storage.crash_on_delete = false;
    boot(ResetClass.power);
    assert(!_persisted && !Storage.full && exists(1));
    foreach (uint i; 2 .. 10)
        assert(!exists(i));
    retry();
    assert(_persisted && exists(1) && exists(2) && !exists(3));

    // With room, a boot after a crash saves once and leaves the older revisions.
    boot(ResetClass.crash);
    assert(_persisted && Storage.writes == 1 && !Storage.deletes && exists(1) && exists(3));
    boot(ResetClass.crash);
    assert(_persisted && !Storage.writes && !Storage.deletes);

    // The gesture counts although every power-on crashes in the clean-up.
    Storage.crash_on_delete = true;
    foreach (uint count; 1 .. gesture_count + 1)
    {
        assert(boot(ResetClass.power).one_shot == (count == gesture_count));
        assert(Storage.crashed && Storage.deletes == 1);
    }
    Storage.crash_on_delete = Storage.crashed = false;

    void remove_all()
    {
        foreach (uint i; 0 .. 20)
        {
            const(char)[] path = revision_path(i);
            FileRequest request;
            run_file_request(request, (ref r) => delete_file(r, path));
        }
    }
    remove_all();
    put(0, record.bytes);
    boot(ResetClass.crash);
    assert(_persisted && !Storage.deletes && exists(0) && exists(1));

    remove_all();
    assert(unmount_filesystem("conf"));
    assert(remove_directory(root));
}

unittest
{
    BootState state;
    state.trusted_revision = 42;
    state.image[0] = 1;
    state.pending = true;
    BootRecord record = BootRecord(state);
    auto data = cast(ubyte[])record.bytes;
    assert(record.valid && record.state == state);
    foreach (i; 0 .. BootRecord.sizeof)
    {
        data[i] ^= 1;
        assert(!record.valid);
        data[i] ^= 1;
    }
    assert(!record.valid(data.length - 1));
    OtaImage image;
    image.id[0] = 2;
    image.pending = true;
    assert(reconcile_image(state, image) && state.pending && state.image == image.id);
    assert(!reconcile_image(state, image) && state.pending);
    image.pending = false;
    assert(!reconcile_image(state, image) && state.pending);
    state.rollback[0] = 3;
    assert(!reconcile_image(state, image) && state.rollback[0] == 3);
    image.id = state.rollback;
    image.pending = true;
    assert(reconcile_image(state, image) && !state.pending && state.rollback == ImageId.init);
    assert(!reconcile_image(state, image) && !state.pending);
    image.id[0] = 4;
    assert(reconcile_image(state, image) && state.pending);
}

unittest
{
    const old_state = _state;
    const old_stored = _stored;
    const old_have_stored = _have_stored;
    scope(exit)
    {
        _state = old_state;
        _stored = old_stored;
        _have_stored = old_have_stored;
    }
    _state = _stored = BootState.init;
    _have_stored = false;
    uint writes;
    bool succeeds;
    bool persist(const(ubyte)[] data)
    {
        ++writes;
        return succeeds;
    }
    assert(!write_state!persist() && !_have_stored && writes == 1);
    succeeds = true;
    assert(write_state!persist() && _have_stored && writes == 2);
    assert(write_state!persist() && writes == 2);
    _state.trusted_revision = 7;
    succeeds = false;
    assert(!write_state!persist() && _stored.trusted_revision == 0 && writes == 3);
    succeeds = true;
    assert(write_state!persist() && _stored.trusted_revision == 7 && writes == 4);

    version (Embedded) {}
    else static if (file_state)
    {
        import urt.file : host_create_directory = create_directory, host_remove_directory = remove_directory;
        import manager.fs : create_directory, mount_filesystem, process_file_completions, remove_directory, unmount_filesystem;
        import driver.fs.host : host_backend;

        enum root = "bootguard_test.tmp";
        assert(host_create_directory(root));
        assert(mount_filesystem("conf", host_backend(root)));
        scope(exit) _storage = false;

        static struct Ready
        {
            bool set;
        nothrow @nogc:
            void raise()
            {
                set = true;
            }
        }
        Ready ready;
        FileTransfer file;
        FileRequest request;
        void read()
        {
            ready.set = false;
            _record_size = 0;
            boot_guard_read(&ready.raise);
            process_file_completions(() => ready.set);
        }

        read();
        assert(_storage && !_record_size);
        _state.trusted_revision = 8;
        BootRecord record = BootRecord(_state);
        save_file(file, boot_state_path, record.bytes);
        process_file_completions(() => !file.pending);
        assert(file.result);
        read();
        assert(_storage && _record_size == BootRecord.sizeof && _record.valid && _record.state.trusted_revision == 8);
        delete_file(request, boot_state_path);
        process_file_completions(() => !request.pending);
        create_directory(request, boot_state_path);
        process_file_completions(() => !request.pending);
        read();
        assert(!_storage);
        remove_directory(request, boot_state_path);
        process_file_completions(() => !request.pending);

        assert(unmount_filesystem("conf"));
        assert(host_remove_directory(root));
    }
}

unittest
{
    const old_state = _state;
    const old_image_known = _image_known;
    const old_accept_pending = _accept_pending;
    scope(exit)
    {
        _state = old_state;
        _image_known = old_image_known;
        _accept_pending = old_accept_pending;
    }
    _state = BootState.init;
    _image_known = true;
    _accept_pending = true;
    uint saves, accepts, selections, reboots;
    bool saved, accepted, selected;
    bool persist() { ++saves; return saved; }
    bool accept() { assert(saved); ++accepts; return accepted; }
    bool revert(ref const ImageId image) { assert(saved && image == _state.rollback); ++selections; return selected; }
    void reboot() { assert(selected); ++reboots; }
    alias commit = commit_transition!(persist, accept, revert, reboot);
    assert(!commit() && saves == 1 && accepts == 0 && selections == 0);
    saved = true;
    assert(!commit() && accepts == 1 && _accept_pending);
    accepted = true;
    assert(commit() && accepts == 2 && !_accept_pending);
    _state.rollback[0] = 5;
    saved = false;
    assert(!commit() && selections == 0 && reboots == 0);
    saved = true;
    assert(!commit() && selections == 1 && reboots == 0 && _state.rollback[0] == 5);
    selected = true;
    assert(commit() && selections == 2 && reboots == 1);
    _image_known = false;
    assert(commit() && selections == 2 && reboots == 1);
}
