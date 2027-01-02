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
        if (_kind == Kind.format)
            return fs.format_filesystem(_request, null);
        fs.run_file_job(_request, _path[], &work, cast(void*)this);
    }

private:
    enum list_page = 512;

    fs.FileRequest _request;
    fs.FileVolumeInfo _info;
    fs.Directory _directory;
    MutableString!0 _out;
    String _path;
    String _text;
    ulong _total;
    uint _count;
    CommandCompletionState _state;
    Kind _kind;
    bool _end;
    bool _cancelled;

    static fs.Result work(ref fs.FileJob job, void* arg)
    {
        FsCommand self = cast(FsCommand)arg;
        final switch (self._kind)
        {
            case Kind.info:
                return job.info(self._info);
            case Kind.write:
                return job.save(self._path[], self._text[]);
            case Kind.remove:
                return job.remove(self._path[]);
            case Kind.format:
                assert(false);
            case Kind.list:
                fs.Result result = self._directory.is_open ? fs.Result.success : job.open(self._directory, self._path[]);
                if (!result)
                    return result;
                fs.DirEntry entry;
                while (!self._cancelled && self._out.length < list_page)
                {
                    result = job.read(self._directory, entry, self._end);
                    if (!result || self._end)
                        break;
                    self._out.append(self._out.length ? "\n" : "", entry.is_directory ? "d " : "  ", entry.size, "\t", entry.name);
                    self._total += entry.size;
                    ++self._count;
                }
                if (!result || self._end || self._cancelled)
                    job.close(self._directory);
                return result;
        }
    }

    void done(ref fs.FileRequest request)
    {
        fs.Result result = request.result;
        if (const(char)[] why = refusal(result))
            session.write_line(names[_kind], ": ", why);
        else final switch (_kind)
        {
            case Kind.info:
                if (result)
                    session.write_line(_info.name, ": ", _info.used, " / ", _info.total, " bytes used, ", _info.total - _info.used, " free");
                else
                    session.write_line(_info.name, ": info failed (backend error ", _info.backend_error, ")");
                break;
            case Kind.write:
                if (result)
                    session.write_line("wrote ", _text.length, " bytes to '", _path[], "'");
                else
                    session.write_line("write failed: ", result.system_code);
                break;
            case Kind.remove:
                session.write_line(result ? "deleted" : "delete failed");
                break;
            case Kind.format:
                session.write_line(result ? "format: complete" : "format: failed");
                break;
            case Kind.list:
                if (_out.length)
                    session.write_line(_out[]);
                _out.clear();
                if (result && !_end && !_cancelled)
                    return fs.run_file_job(_request, _path[], &work, cast(void*)this);
                if (!result)
                    session.write_line("cannot list '", _path[], "'");
                else if (_end)
                    session.write_line(_count, " entries, ", _total, " bytes");
                break;
        }
        _state = result ? CommandCompletionState.finished : CommandCompletionState.error;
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
        _file.request.callback = &opened;
        fs.run_file_job(_file.request, _path[], &open, cast(void*)this);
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
        _file.request.callback = null;
        fs.run_file_job(_file.request, _file.file, &close, cast(void*)this);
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

    static fs.Result open(ref fs.FileJob job, void* arg)
    {
        FileRead self = cast(FileRead)arg;
        fs.Result result = job.open(self._file.file, self._path[], fs.FileOpenMode.ReadExisting);
        return result ? job.size(self._file.file, self._file.remaining) : result;
    }

    static fs.Result close(ref fs.FileJob job, void* arg)
        => job.close((cast(FileRead)arg)._file.file);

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
        if (!request.result)
        {
            session.write_line("read failed / not found: '", _path[], "'");
            _stopping = true;
            return;
        }
        session.write(tconcat(_file.remaining, " bytes: "));
        _file.remaining = FileProducer.to_eof;
        session.feed_output(&_file.produce);
    }
}
