module manager.system;

import urt.array;
import urt.log;
import urt.mem;
import urt.mem.pagepool;
import urt.mem.temp : tconcat;
import urt.meta.nullable;
import urt.string;
import urt.system;
import urt.time;
import urt.variant : Variant;

import manager.bootguard : boot_guard_status;
import manager.saved_config : config_unsaved;

import manager.console.command : CommandState;
import driver.system : has_download_mode, has_netboot, reset_reason, system_reboot, system_reset_to_bootloader;

import manager : get_module, g_app;
import manager.console.session;
import manager.console.function_command : TabComplete;
import manager.log;

version (fs) import fs = manager.fs;

import router.iface.packet : has_framing_diagnostics;
static if (has_framing_diagnostics)
    import router.iface.packet : packet_room_copies;

nothrow @nogc:


__gshared String hostname = StringLit!("OpenWatt"); // TODO: we need to make this thing...

// Factory identity: an out-of-box device names itself after its node id, so a fleet of
// fresh units is tellable-apart at every surface that shows the name (beacons, the
// provisioning AP's SSID, BLE advertising). startup.conf's set-hostname overrides it.
void apply_factory_hostname()
{
    import urt.conv : format_uint;

    if (hostname[] != "OpenWatt")
        return;
    char[13] buf = "openwatt-0000";
    format_uint(node_id() & 0xFFFF, buf[9 .. 13], 16, 4, '0');
    hostname = buf[].make_string();
}


ulong node_id()
{
    import urt.conv : format_uint, parse_uint;
    import urt.file : load_file, save_file;

    if (_node_id != 0)
        return _node_id;

    {
        import driver.system : unique_device_id;
        ulong hw = unique_device_id();
        if (hw)
        {
            _node_id = hw;
            return _node_id;
        }
    }

    version (Embedded)
    {
        log_warning("system", "no hardware device id on this platform; peering identity unavailable");
        return 0;
    }
    else
    {
        char[] stored = cast(char[])load_file(node_id_path);
        if (stored.length >= 16)
        {
            size_t taken;
            ulong id = parse_uint(stored[0 .. 16], &taken, 16);
            if (taken == 16 && id != 0)
                _node_id = id;
        }
        if (stored)
            free(stored);
        if (_node_id != 0)
            return _node_id;

        _node_id = generate_node_id();

        char[17] buf = void;
        format_uint(_node_id, buf[0 .. 16], 16, 16, '0');
        buf[16] = '\n';
        if (save_file(node_id_path, buf[]).failed)
            log_warning("system", "couldn't persist node id to ", node_id_path, "; identity is ephemeral this boot");
        return _node_id;
    }
}


void log_level(Session session, Severity severity)
{
    get_module!LogModule.set_max_severity(severity);
}

__gshared bool hostname_explicit;

void set_hostname(Session session, const(char)[] hostname)
{
    .hostname = hostname.make_string();
    hostname_explicit = true;
    g_app.config_dirty = true;
    set_log_hostname(.hostname[]);   // keep log HOSTNAME stamping in sync
}

void get_hostname(Session session)
{
    session.write_line(hostname);
}

void rng(Session session)
{
    import core.volatile : volatileLoad;
    import urt.conv : format_uint;
    import urt.crypto.random : crypto_random_bytes;

    ubyte[32] data = 0;
    foreach (call; 0 .. 2)
    {
        data[] = 0;
        const ok = crypto_random_bytes(data[]).succeeded;
        char[64] hex = void;
        foreach (i, b; data)
            format_uint(b, hex[i * 2 .. i * 2 + 2], 16, 2, '0');
        session.write_line(ok ? "ok " : "FAILED ", hex[]);
    }

    uint failures, ones;
    const start = getTime();
    foreach (i; 0 .. 512)
    {
        if (!crypto_random_bytes(data[]).succeeded)
        {
            ++failures;
            continue;
        }
        foreach (b; data)
            for (uint v = b; v; v &= v - 1)
                ++ones;
    }
    const elapsed = getTime() - start;
    session.write_line("16384 bytes: failures ", failures, ", one bits ", ones, " of 131072, ", elapsed.as!"usecs", " us");
    char[8] reg = void;
    format_uint(volatileLoad(cast(uint*)0x0181_3004), reg[], 16, 8, '0');
    session.write_line("clock ", reg[]);
    format_uint(volatileLoad(cast(uint*)0x000e_3004), reg[], 16, 8, '0');
    session.write_line("status ", reg[]);
}

// Asks the secure firmware which radio processor calls it has and reads the shared memory table. Starts nothing.
private extern(C) extern __gshared ulong _translation_tables;

private long secure_call(ref ulong[8] r)
{
    const first = r;
    foreach (attempt; 0 .. 1000)
    {
        asm nothrow @nogc
        {
            "ldp x0, x1, [%0]; ldp x2, x3, [%0, #16]; ldp x4, x5, [%0, #32]; ldp x6, x7, [%0, #48]; smc #0; stp x0, x1, [%0]; stp x2, x3, [%0, #16]; str x6, [%0, #48]"
                : : "r"(r.ptr) : "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17", "memory";
        }
        if (r[0] != 1)
            return cast(long)r[0];
        // interrupted: resume with the session it returned in x6
        const session = r[6];
        r = first;
        r[0] = 1;
        r[6] = session;
    }
    return 1;
}

private void secure_query(Session session, const(char)[] what, uint command, bool fast, ulong arg)
{
    ulong[8] r = [0x4200_0000u | (fast ? 0x8000_0000u : 0) | command, 1, arg, 0, 0, 0, 0, 0];
    const status = secure_call(r);
    session.write_line(what, ": status ", status, ", result ", r[1]);
}

void wcss(Session session)
{
    import core.volatile : volatileLoad, volatileStore;

    static immutable uint[6] calls = [0x201, 0x202, 0x205, 0x206, 0x207, 0x50a];
    ulong el;
    asm nothrow @nogc { "mrs %0, CurrentEL" : "=r"(el); }
    session.write_line("exception level ", el >> 2);
    foreach (call; calls)
        secure_query(session, tconcat("call ", call, " available"), 0x601, true, 0x0200_0000 | call);
    secure_query(session, "radio processor supported", 0x207, false, 6);

    // 2 MiB from the shared memory, as Device and never executed
    enum size_t smem = 0x4aa0_0000;
    auto entry = &_translation_tables + 512 + (smem >> 21);
    const before = volatileLoad(entry);
    if (before == 0)
    {
        volatileStore(entry, smem | 0x0040_0000_0000_0401);
        asm nothrow @nogc { "dsb ishst; isb" ::: "memory"; }
    }
    else
        session.write_line("shared memory was already mapped");

    static uint at(size_t offset)
        => volatileLoad(cast(uint*)(smem + offset));

    session.write_line("smem version ", at(64 + 7 * 4) >> 16, ", initialized ", at(192), ", free ", at(196), ", available ", at(200));
    enum size_t table = 0x10_0000 - 0x1000;
    session.write_line("partition table ", at(table), " version ", at(table + 4), " entries ", at(table + 8));
    if (at(table) == 0x434f_5424)
        foreach (i; 0 .. at(table + 8) < 20 ? at(table + 8) : 20)
        {
            const e = table + 32 + i * 48;
            session.write_line("  offset ", at(e), " size ", at(e + 4), " hosts ", at(e + 12) & 0xffff, " ", at(e + 12) >> 16);
        }
    foreach (i; 0 .. 512)
        if (at(208 + i * 16))
            session.write_line("  item ", i, " offset ", at(212 + i * 16), " size ", at(216 + i * 16));
}

void uptime(Session session)
{
    session.write_line(getAppTime());
}

Array!String sysinfo_suggest(bool, const(char)[] arg_name, const(char)[]) nothrow @nogc
{
    import urt.string : startsWith;

    __gshared const String[19] properties = [
        StringLit!"build",
        StringLit!"config-dirty",
        StringLit!"hostname",
        StringLit!"node-id",
        StringLit!"os",
        StringLit!"processor",
        StringLit!"total",
        StringLit!"used",
        StringLit!"peak",
        StringLit!"largest",
        StringLit!"ext-total",
        StringLit!"ext-used",
        StringLit!"ext-peak",
        StringLit!"ext-largest",
        StringLit!"stack-peak",
        StringLit!"stack-size",
        StringLit!"uptime",
        StringLit!"time",
        StringLit!"reset-reason"
    ];

    Array!String completions;
    foreach (ref prop; properties)
    {
        if (prop[].startsWith(arg_name))
            completions ~= prop;
    }
    return completions;
}

private void write_pool_line(Session session, ref const MemoryPool p) nothrow @nogc
{
    // Pad pool name to a fixed width so columns line up across pools
    // (BL808 M0 prints DTCM/OCRAM/PSRAM stacked).
    enum size_t label_width = 8;
    char[label_width] label_buf = ' ';
    auto n = p.name.length < label_width - 1 ? p.name.length : label_width - 1;
    label_buf[0 .. n] = p.name[0 .. n];
    label_buf[n] = ':';

    if (p.largest_free > 0)
        session.write_line(label_buf[],
            p.used.format_bytes(), " / ", p.total.format_bytes(),
            " (peak ", p.peak_used.format_bytes(),
            ", max ", p.largest_free.format_bytes(), ")");
    else
        session.write_line(label_buf[],
            p.used.format_bytes(), " / ", p.total.format_bytes(),
            " (peak ", p.peak_used.format_bytes(), ")");
}

@TabComplete(&sysinfo_suggest)
void sysinfo(Session session, const(Variant)[] args)
{
    import urt.string : icmp;

    SystemInfo info = get_sysinfo();

    if (args.length == 0)
    {
        session.write_line("Hostname: ", hostname[]);
        session.write_line("Node-Id:  ", format_node_id());
        session.write_line("OS:       ", info.os_name);
        session.write_line("CPU:      ", info.processor);
        session.write_line("Build:    ", info.build);
        foreach (ref p; info.pools)
        {
            if (p.total > 0)
                session.write_pool_line(p);
        }
        static if (__traits(compiles, page_pool_stats(0)))
        {
            foreach (i; 0 .. page_pool_num_categories() + 1)
            {
                ubyte category = i < page_pool_num_categories() ? cast(ubyte)i : page_category_heap;
                PagePoolStats s = page_pool_stats(category);
                session.write_line(i ? "          " : "Pages:    ", category == page_category_heap ? "heap" : tconcat(page_payload_size(category), "B"),
                                   ": ", s.pages_in_use, " (peak ", s.high_water, ", failed ", s.fail_count, ')');
            }
        }
        static if (has_framing_diagnostics)
        {
            if (uint copies = packet_room_copies())
                session.write_line("Reframed: ", copies, " frames copied for want of head or tail room");
        }
        if (info.stack_size > 0)
            session.write_line("Stack:    ", info.stack_peak.format_bytes(), " / ", info.stack_size.format_bytes());
        else if (info.stack_peak > 0)
            session.write_line("Stack:    ", info.stack_peak.format_bytes());
        session.write_line("Uptime:   ", seconds(getAppTime().as!"seconds"));
        session.write_line("Time:     ", getDateTime(), wall_time_set() ? "" : "  (unsynchronised)");
        session.write_line("Config:   ", config_unsaved() ? "modified" : "saved");
        session.write_line("Boot:     ", boot_guard_status());
        if (const(char)[] reason = reset_reason())
            session.write_line("Reset:    ", reason);
    }
    else foreach (ref arg; args)
    {
        if (!arg.isString)
        {
            session.write_line("Error: Arguments must be property names");
            continue;
        }

        const(char)[] prop = arg.asString;
        if (icmp(prop, "config-dirty") == 0)
            session.write_line(config_unsaved());
        else if (icmp(prop, "hostname") == 0)
            session.write_line(hostname[]);
        else if (icmp(prop, "node-id") == 0)
            session.write_line(format_node_id());
        else if (icmp(prop, "os") == 0)
            session.write_line(info.os_name);
        else if (icmp(prop, "processor") == 0)
            session.write_line(info.processor);
        else if (icmp(prop, "build") == 0)
            session.write_line(info.build);
        else if (icmp(prop, "total") == 0)
            session.write_line(info.pools[0].total.format_bytes());
        else if (icmp(prop, "used") == 0)
            session.write_line(info.pools[0].used.format_bytes());
        else if (icmp(prop, "peak") == 0)
            session.write_line(info.pools[0].peak_used.format_bytes());
        else if (icmp(prop, "largest") == 0)
            session.write_line(info.pools[0].largest_free.format_bytes());
        else if (icmp(prop, "ext-total") == 0)
            session.write_line(info.pools[1].total.format_bytes());
        else if (icmp(prop, "ext-used") == 0)
            session.write_line(info.pools[1].used.format_bytes());
        else if (icmp(prop, "ext-peak") == 0)
            session.write_line(info.pools[1].peak_used.format_bytes());
        else if (icmp(prop, "ext-largest") == 0)
            session.write_line(info.pools[1].largest_free.format_bytes());
        else if (icmp(prop, "stack-peak") == 0)
            session.write_line(info.stack_peak.format_bytes());
        else if (icmp(prop, "stack-size") == 0)
            session.write_line(info.stack_size.format_bytes());
        else if (icmp(prop, "uptime") == 0)
            session.write_line(seconds(getAppTime().as!"seconds"));
        else if (icmp(prop, "time") == 0)
            session.write_line(getDateTime());
        else if (icmp(prop, "reset-reason") == 0)
            session.write_line(reset_reason());
        else
            session.write_line("Unknown property: ", prop);
    }
}

void show_time(Session session)
{
    session.write_line(getDateTime());
}

CommandState reboot(Session session, Nullable!uint bootloader, Nullable!bool netboot, Nullable!bool crash, Nullable!bool hang)
{
    static if (has_netboot)
    {
        import driver.system : boot_settings_busy;
        if (boot_settings_busy())
        {
            session.write_line("reboot: boot settings operation in progress");
            return null;
        }
    }
    if (crash && crash.value)
    {
        session.write_line("reboot: crashing...");
        abort();
    }
    if (hang && hang.value)
    {
        session.write_line("reboot: hanging until the watchdog bites...");
        for (;;)
        {}
    }
    if (bootloader && bootloader.value)
    {
        static if (has_download_mode)
        {
            session.write_line("reboot: entering bootloader...");
            if (!system_reset_to_bootloader())
                session.write_line("reboot: could not enter the bootloader");
            return null;
        }
        else
        {
            session.write_line("reboot: no bootloader mode on this platform");
            return null;
        }
    }
    if (netboot && netboot.value)
    {
        static if (has_netboot)
        {
            import driver.system : netboot_command;
            session.write_line("reboot: netbooting...");
            return netboot_command(session);
        }
        else
            session.write_line("reboot: no netboot on this platform");
        return null;
    }
    session.write_line("reboot: rebooting...");
    system_reboot();
    return null;
}

version (fs)
{
    import manager.console.command : CommandCompletionState;

    CommandState fs_info(Session session)
        => launch(session, FsCommand.Kind.info);

    CommandState fs_write(Session session, const(char)[] name, const(char)[] text)
        => launch(session, FsCommand.Kind.write, name, text);

    CommandState fs_read(Session session, const(char)[] name)
        => alloc!FileRead(session, name);

    CommandState fs_ls(Session session, Nullable!(const(char)[]) path)
        => launch(session, FsCommand.Kind.list, path ? path.value : null);

    CommandState fs_rm(Session session, const(char)[] name)
        => launch(session, FsCommand.Kind.remove, name);

    CommandState fs_format(Session session)
    {
        CommandState command = launch(session, FsCommand.Kind.format);
        if (command)
            session.write_line("format: erasing filesystem...");
        return command;
    }

    version (Tiny) {} else
    void fs_mount(Session session, const(char)[] fs, const(char)[] mountpoint, Nullable!(const(char)[]) region, Nullable!(const(char)[]) path)
    {
        import manager.fs : mount_filesystem;

        if (!!region == !!path)
        {
            session.write_line("mount: specify exactly one of region= or path=");
            return;
        }
        if (mount_filesystem(mountpoint, fs, region ? region.value : null, path ? path.value : null))
            session.write_line("mounted ", fs, " at '", mountpoint, "'");
        else
            session.write_line("mount failed: ", fs, " at '", mountpoint, "'");
    }
}

version (AllocTracking)
{
    import urt.mem.profile.record;

    void alloc_stats_cmd(Session session)
    {
        alloc_print_stats((const(char)[] line) { session.write_line(line); });
    }

    void alloc_mark_cmd(Session session)
    {
        alloc_mark_baseline();
        session.write_line("alloc baseline marked at serial ", alloc_baseline());
    }

    void alloc_leaks_cmd(Session session, Duration age = seconds(60))
    {
        alloc_print_leaks(age, (const(char)[] line) { session.write_line(line); });
    }
}

version (AllocProfile)
{
    import urt.mem.profile.log;

    void alloc_profile_cmd(Session session)
    {
        alloc_profile_stats((const(char)[] line) { session.write_line(line); });
    }

    void alloc_reset_cmd(Session session)
    {
        alloc_profile_reset_peaks();
        session.write_line("allocation peaks reset");
    }

    void alloc_log_cmd(Session session, bool enable)
    {
        alloc_profile_logging(enable);
        session.write_line("allocation event stream ", enable ? "on" : "off");
    }

    void alloc_mark_point_cmd(Session session, const(char)[] label)
    {
        alloc_profile_mark(label);
    }
}

auto sleep(Session session, Duration duration)
{
    import manager.console.command;

    static class SleepCommandState : CommandState
    {
    nothrow @nogc:

        ~this() {}
        MonoTime wake_time;

        this(Session session, Duration duration)
        {
            super(session, null);
            wake_time = getTime() + duration;
        }

        override CommandCompletionState update()
        {
            if (getTime() >= wake_time)
                return CommandCompletionState.finished;
            return CommandCompletionState.in_progress;
        }

        override void request_cancel()
        {
            wake_time = MonoTime();
        }
    }

    return alloc!SleepCommandState(session, duration);
}

private:

__gshared ulong _node_id;
enum node_id_path = "conf/node.id";

const(char)[] format_node_id()
{
    import urt.conv : format_uint;
    import urt.mem.temp : talloc;

    char[] buf = cast(char[])talloc(16);
    format_uint(node_id(), buf, 16, 16, '0');
    return buf;
}

ulong generate_node_id()
{
    import urt.crypto.random : crypto_random_bytes;
    import urt.rand : Rand, rand, srand;

    ulong id;
    while (true)
    {
        if (crypto_random_bytes((cast(ubyte*)&id)[0 .. id.sizeof]).failed)
        {
            // no system RNG on this build; PCG over the clocks is good enough for a one-time id
            Rand rng;
            srand(getSysTime().ticks, getTime().ticks, rng);
            id = ulong(rand(rng)) << 32 | rand(rng);
        }
        if (id != 0)
            return id;
    }
}


// Helper function to format bytes with appropriate unit
auto format_bytes(ulong bytes) nothrow @nogc
{
    import urt.mem.temp : tconcat;

    if (bytes < 1024)
        return tconcat(bytes, " B");
    else if (bytes < 1024 * 1024)
        return tconcat(bytes / 1024, " KB");
    else if (bytes < 1024 * 1024 * 1024)
        return tconcat(bytes / (1024 * 1024), " MB");
    else
        return tconcat(bytes / (1024 * 1024 * 1024), " GB");
}

version (fs):

const(char)[] refusal(fs.Result result)
{
    if (result == fs.file_busy)
        return "filesystem busy";
    if (result == fs.InternalResult.invalid_parameter)
        return "invalid path";
    if (result == fs.not_mounted)
        return "not mounted";
    if (result == fs.InternalResult.unsupported)
        return "not supported";
    return null;
}

CommandState launch(Session session, FsCommand.Kind kind, const(char)[] path = null, const(char)[] text = null)
{
    FsCommand command = alloc!FsCommand(session, kind, path, text);
    if (command)
        command.start();
    return command;
}

final class FsCommand : CommandState
{
nothrow @nogc:
    enum Kind : ubyte { info, write, remove, format, list }
    static immutable string[Kind.max + 1] names = [ "info", "write", "rm", "format", "ls" ];

    ~this() {}

    this(Session session, Kind kind, const(char)[] path, const(char)[] text)
    {
        super(session, null);
        _kind = kind;
        _path = path.make_string();
        _text = text.make_string();
    }

    override CommandCompletionState update()
        => _state;

    override void request_cancel()
    {
        _cancelled = true;
    }

    void start()
    {
        _request.callback = &done;
        final switch (_kind)
        {
            case Kind.info:
                return fs.get_volume_info(_request, null, _info);
            case Kind.write:
                _transfer.callback = &written;
                return fs.save_file(_transfer, _path[], _text[]);
            case Kind.remove:
                return fs.delete_file(_request, _path[]);
            case Kind.format:
                return fs.format_filesystem(_request, null);
            case Kind.list:
                return fs.open(_request, _directory, _path[]);
        }
    }

private:
    fs.FileRequest _request;
    fs.FileTransfer _transfer;
    fs.FileVolumeInfo _info;
    fs.Directory _directory;
    fs.DirEntry _entry;
    String _path;
    String _text;
    ulong _total;
    uint _count;
    CommandCompletionState _state;
    Kind _kind;
    bool _cancelled;
    bool _listing;
    bool _closing;

    void finish(bool success)
    {
        _state = success ? CommandCompletionState.finished : CommandCompletionState.error;
    }

    bool refused(fs.Result result)
    {
        const(char)[] why = refusal(result);
        if (!why)
            return false;
        session.write_line(names[_kind], ": ", why);
        finish(false);
        return true;
    }

    void next()
    {
        if (_cancelled)
            return close();
        fs.read(_request, _directory, _entry);
    }

    void close()
    {
        _closing = true;
        fs.close(_request, _directory);
    }

    void listed(ref fs.FileRequest request)
    {
        if (_closing)
        {
            session.write_line(_count, " entries, ", _total, " bytes");
            return finish(!_cancelled);
        }
        if (!_listing)
        {
            if (!request.result)
            {
                session.write_line("cannot list '", _path[], "'");
                return finish(false);
            }
            _listing = true;
            return next();
        }
        if (!request.result || request.at_end)
            return close();
        session.write_line(_entry.is_directory ? "d " : "  ", _entry.size, "\t", _entry.name);
        _total += _entry.size;
        ++_count;
        next();
    }

    void done(ref fs.FileRequest request)
    {
        if (!_listing && refused(request.result))
            return;
        final switch (_kind)
        {
            case Kind.info:
                if (request.result)
                {
                    session.write_line(_info.name, ": ", _info.used, " / ", _info.total, " bytes used, ", _info.total - _info.used, " free");
                    session.write_line("open handles: ", _info.open_handles);
                }
                else
                    session.write_line(_info.name, ": info failed (backend error ", _info.backend_error, ")");
                break;
            case Kind.remove:
                session.write_line(request.result ? "deleted" : "delete failed");
                break;
            case Kind.format:
                session.write_line(request.result ? "format: complete" : "format: failed");
                break;
            case Kind.list:
                return listed(request);
            case Kind.write:
                assert(false);
        }
        finish(request.result.succeeded);
    }

    void written(ref fs.FileTransfer transfer)
    {
        if (refused(transfer.result))
            return;
        if (transfer.result)
            session.write_line("wrote ", _text.length, " bytes to '", _path[], "'");
        else
            session.write_line("write failed: ", transfer.result.system_code);
        finish(transfer.result.succeeded);
    }
}

final class FileRead : CommandState
{
    import router.stream.file : FileProducer;
nothrow @nogc:

    ~this() {}

    this(Session session, const(char)[] name)
    {
        super(session, null);
        _path = name.make_string();
        _file.woken = &woken;
        fs.open(arm(&opened), _file.file, _path[], fs.FileOpenMode.ReadExisting);
    }

    override CommandCompletionState update()
    {
        if (!_stopping && (_file.busy || session.output_busy))
            return CommandCompletionState.in_progress;
        stop();
        if (_file.busy)
            return CommandCompletionState.in_progress;
        _file.release();
        if (!_file.file.is_open)
            return CommandCompletionState.finished;
        fs.close(arm(null), _file.file);
        return CommandCompletionState.in_progress;
    }

    override void request_cancel()
    {
        stop();
    }

private:
    FileProducer _file;
    String _path;
    bool _stopping;

    ref fs.FileRequest arm(fs.FileCompletion callback) return
    {
        _file.request.callback = callback;
        return _file.request;
    }

    void stop()
    {
        if (_stopping)
            return;
        _stopping = true;
        session.release_output(&_file.produce);
        session.write_line();
        if (!_file.failure)
            session.write_line("read failed: ", _file.failure.system_code);
    }

    void woken()
    {
        if (!_stopping)
            session.feed_output(&_file.produce);
    }

    void opened(ref fs.FileRequest request)
    {
        if (_stopping)
            return;
        if (request.result)
            return fs.get_size(arm(&sized), _file.file, _file.remaining);
        session.write_line("read failed / not found: '", _path[], "'");
        _stopping = true;
    }

    void sized(ref fs.FileRequest request)
    {
        if (_stopping)
            return;
        session.write(tconcat(_file.remaining, " bytes: "));
        _file.remaining = request.result ? FileProducer.to_eof : 0;
        session.feed_output(&_file.produce);
    }
}
