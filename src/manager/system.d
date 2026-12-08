module manager.system;

import urt.array;
import urt.driver.reset : has_download_mode, system_reset_to_bootloader;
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

import driver.system : reset_reason, system_reboot;

import manager : get_module, g_app;
import manager.console.session;
import manager.console.function_command : TabComplete;
import manager.log;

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
        session.write_line("Config:   ", g_app.config_dirty ? "modified" : "saved");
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
            session.write_line(g_app.config_dirty);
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

void reboot(Session session, Nullable!uint bootloader, Nullable!bool crash, Nullable!bool hang)
{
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
            return;
        }
        else
        {
            session.write_line("reboot: no bootloader mode on this platform");
            return;
        }
    }
    session.write_line("reboot: rebooting...");
    system_reboot();
}

version (UseSpiffs)   version = HasFormatFilesystem;
version (UseLittleFS) version = HasFormatFilesystem;
version (HasFormatFilesystem) version = HasFilesystem;
version (UseTuyaUF) version = HasFilesystem;

version (HasFilesystem)
{
    import urt.file : close, delete_file, File, FileOpenMode, get_size, open, save_file;
    import urt.mem.temp : tconcat;
    import urt.result : Result;
    import manager.async_file : reactor_files_supported;
    import manager.console.command : CommandState, CommandCompletionState;
    import router.stream.file : FileProducer;

    // Whichever backend is built; littlefs wins when both are.
    version (UseLittleFS)
    {
        import urt.driver.fs.littlefs;
        private alias Fs = LittleFsBackend;
    }
    else version (UseSpiffs)
    {
        import urt.driver.fs.spiffs;
        private alias Fs = SpiffsBackend;
    }
    else
    {
        import urt.driver.fs.tuya_uf : TuyaUfBackend;
        private alias Fs = TuyaUfBackend;
    }

    void fs_info(Session session)
    {
        version (HasFormatFilesystem)
        {
            static if (reactor_files_supported)
            {
                if (filesystem_formatting)
                {
                    session.write_line("format: in progress");
                    return;
                }
            }
            ulong total, used;
            if (!Fs.info(total, used))
            {
                session.write_line(Fs.name, ": not mounted (last error ", Fs.last_error(), ")");
                return;
            }
            session.write_line(Fs.name, ": ", used, " / ", total, " bytes used, ", total - used, " free");
            version (UseLittleFS)
                session.write_line("open handles: ", Fs.open_handles());
        }
        else
        {
            import manager.async_file : reactor_files_supported;

            static if (reactor_files_supported)
            {
                import manager.async_file : have_startup_files;
                session.write_line(have_startup_files() ? "Tuya UF: root configured" : "Tuya UF: no root configured");
            }
            else
                session.write_line(Fs.available() ? "Tuya UF: mounted" : "Tuya UF: not mounted");
        }
    }

    void fs_write(Session session, const(char)[] name, const(char)[] text)
    {
        Result r = save_file(name, cast(const(void)[])text);
        if (r)
            session.write_line("wrote ", text.length, " bytes to '", name, "'");
        else
        {
            version (HasFormatFilesystem)
                session.write_line("write failed: ", r.system_code, " (backend error ", Fs.last_error(), ")");
            else
                session.write_line("write failed: ", r.system_code);
        }
    }

    CommandState fs_read(Session session, const(char)[] name)
    {
        File file;
        if (!file.open(name, FileOpenMode.ReadExisting))
        {
            version (HasFormatFilesystem)
                session.write_line("read failed / not found: '", name, "' (backend error ", Fs.last_error(), ")");
            else
                session.write_line("read failed / not found: '", name, "'");
            return null;
        }
        return alloc!FileRead(session, file);
    }

    void fs_ls(Session session, Nullable!(const(char)[]) path)
    {
        import urt.file : Directory, DirEntry, open, read, close;

        const(char)[] dir_path = path ? path.value : null;

        Directory dir;
        if (!dir.open(dir_path))
        {
            session.write_line("cannot list '", dir_path, "'");
            return;
        }

        uint count;
        ulong total;
        DirEntry entry;
        while (dir.read(entry))
        {
            session.write_line(entry.is_directory ? "d " : "  ", entry.size, "\t", entry.name);
            total += entry.size;
            ++count;
        }
        dir.close();
        session.write_line(count, " entries, ", total, " bytes");
    }

    void fs_rm(Session session, const(char)[] name)
    {
        Result r = delete_file(name);
        session.write_line(r ? "deleted" : "delete failed");
    }

    version (HasFormatFilesystem):

    static if (reactor_files_supported)
    {
        import urt.file : FileAdmission, FileOperation, FileRequest;
        import urt.internal.stdc.errno : EBUSY;
        import manager.async_file : ReactorFileOperation;

        __gshared bool filesystem_formatting;

        final class FormatCommandState : CommandState
        {
        nothrow @nogc:

            this(Session session)
            {
                super(session, null);
            }

            ~this() {}

            FileAdmission submit()
                => _operation.submit(FileRequest.format(), &completed, cast(void*)this);

            override CommandCompletionState update()
            {
                if (!_done)
                    return CommandCompletionState.in_progress;
                if (_result)
                {
                    session.write_line("format: complete");
                    return CommandCompletionState.finished;
                }
                if (_result.system_code == EBUSY)
                    session.write_line("format: close open files and directories first");
                else
                    session.write_line("format: failed (", _result.system_code, ")");
                return CommandCompletionState.error;
            }

            // A partition rewrite has no safe interruption point.
            override void request_cancel()
            {
            }

        private:
            ReactorFileOperation _operation;
            Result _result;
            bool _done;

            static void completed(void* context, ref FileOperation operation)
            {
                auto command = cast(FormatCommandState)context;
                command._result = operation.result();
                command._done = true;
                filesystem_formatting = false;
            }
        }

        CommandState fs_format(Session session)
        {
            if (filesystem_formatting)
            {
                session.write_line("format: already in progress");
                return null;
            }
            auto command = alloc!FormatCommandState(session);
            if (command)
            {
                session.close_history();
                if (command.submit() == FileAdmission.accepted)
                {
                    filesystem_formatting = true;
                    session.write_line("format: erasing filesystem...");
                    return command;
                }
                free(command);
            }
            session.write_line("format: could not start");
            return null;
        }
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


version (HasFilesystem)
final class FileRead : CommandState
{
nothrow @nogc:

    ~this() {}

    this(Session session, ref File file)
    {
        super(session, null);
        session.write(tconcat(get_size(file), " bytes: "));
        _file = FileProducer(file, FileProducer.to_eof);
        session.feed_output(&_file.produce);
    }

    override CommandCompletionState update()
    {
        if (!_released && session.output_busy)
            return CommandCompletionState.in_progress;
        finish();
        return CommandCompletionState.finished;
    }

    override void request_cancel()
    {
        finish();
    }

private:
    FileProducer _file;
    bool _released;

    void finish()
    {
        if (_released)
            return;
        _released = true;
        session.release_output(&_file.produce);
        _file.file.close();
        session.write_line();
        if (!_file.failure)
        {
            version (HasFormatFilesystem)
                session.write_line("read failed: ", _file.failure.system_code, " (backend error ", Fs.last_error(), ")");
            else
                session.write_line("read failed: ", _file.failure.system_code);
        }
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
