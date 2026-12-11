module manager.bootguard;

import urt.driver.nvs;
import urt.driver.reset : has_reset_record, reset_record_scratch;
import urt.crc;
import urt.log;
import urt.result : SizeResult;
import urt.string.format : tconcat;
import urt.time;

import manager : g_app;
import manager.features : has;

static if (has!"fs")
{
    import urt.mem : memcpy;
    import urt.result : Result;
    import urt.string : MutableString;

    import manager.config_revision : Persisted;
    import manager.fs : mounted;
}

import driver.system : ResetClass, ImageId, OtaImage, reset_class, reset_reason, ota_running_image, ota_accept_image, ota_previous_image, ota_revert, system_reboot;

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

void boot_guard_read(BootGuardReady ready)
{
    static if (file_state)
    {
        _storage = mounted(boot_state_path);
        if (_storage)
        {
            _ready = ready;
            _state_file.path = boot_state_path;
            _state_file.validate = &valid_boot_state;
            _state_file.produce = &_state_io.produce;
            _state_file.saved = &_state_io.saved;
            return _state_file.load(&_state_io.loaded);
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

enum file_state = !has_nvs && has!"fs";
static if (file_state)
{
    __gshared Persisted _state_file;
    __gshared BootRecord _record;
    __gshared size_t _record_size;
    __gshared BootGuardReady _ready;
    __gshared bool _storage;
}

// The retained record carries the trial where the platform has one; checkpoint() writes it back.
static if (has_reset_record)
{
    __gshared Trial _trial;
    ref Trial trial() => _trial;
}
else
    ref Trial trial() => _state.trial;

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
            _state_file.save();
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
    struct StateIO
    {
    nothrow @nogc:
        void loaded(Result result, const(char)[] data)
        {
            if (!result)
                unreadable_state();
            else if (data)
            {
                _record_size = data.length;
                if (_record_size == BootRecord.sizeof)
                    memcpy(&_record, data.ptr, _record_size);
            }
            BootGuardReady ready = _ready;
            _ready = null;
            ready();
        }

        bool produce(ref MutableString!0 bytes)
        {
            BootRecord record = BootRecord(_state);
            bytes.append(cast(const(char)[])record.bytes);
            return true;
        }

        void saved(Result)
        {
            settle_checkpoint(commit_transition!persisted());
        }
    }
    __gshared StateIO _state_io;

    bool persisted()
        => !!_state_file.result;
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

static if (file_state)
{
    bool valid_boot_state(const(char)[] data)
    {
        if (data.length != BootRecord.sizeof)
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
        import manager.fs : FileRequest, FileTransfer, create_directory, delete_file, mount_filesystem, process_file_completions, remove_directory, save_file, unmount_filesystem;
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
        foreach (revision; 9 .. 11)
        {
            _state.trusted_revision = revision;
            _state_file.saved = null;
            _state_file.save();
            process_file_completions(() => !_state_file.unsaved);
            assert(_state_file.result);
            read();
            assert(_record.valid(_record_size) && _record.state.trusted_revision == revision);
        }
        static immutable string[2] saved_revisions = [ boot_state_path ~ ".1", boot_state_path ~ ".2" ];
        foreach (path; saved_revisions)
        {
            delete_file(request, path);
            process_file_completions(() => !request.pending);
            assert(request.result);
        }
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
