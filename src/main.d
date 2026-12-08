module main;

import urt.array;
import urt.build : build_id;
import urt.driver.debugger : DebugFreeze, debug_freeze;
import urt.fibre : AwakenEvent, Fibre, ResumeHandler;
import urt.file : DirEntry, Directory, File, FileAttributes, FileOpenFlags, FileOpenMode, FileRequest, file_exists, load_file;
static import fs = urt.file;
import urt.lifetime : move;
import urt.log;
import urt.mem;
import urt.result : Result;
import urt.string.format : tconcat;
import urt.system;
import urt.time;

import manager;
import manager.async_file;
import manager.bootguard;
import manager.collection;
import manager.console.session : Session, default_console_session_name;
import manager.features : has;
import manager.panel : Gesture, Indication, end_indication, indicate;
import manager.plugin : has_application_shutdown;
import manager.log : default_log_sink_name, format_log_text,
                     retire_bootstrap_log_sink, set_bootstrap_log_sink;
import manager.saved_config : saved_config_file, valid_saved_config;
import manager.config_revision : load_config_revision, newest_config_revision;

import driver.watchdog;

import driver.system : reboot_pending;

version (Embedded)
    private immutable platform_system_config = import("system.conf");
else
    private enum platform_system_config = "";

version (Windows)    version = SoftwareWatchdogFeed;
else version (linux) version = SoftwareWatchdogFeed;

nothrow @nogc:


extern(C) void app_init_drivers()
{
    import urt.driver : urt_platform_init;
    urt_platform_init();

    version (serial)
    {
        import urt.driver.uart : uart_init;
        uart_init();
    }
    import urt.driver.nvs : nvs_init;
    nvs_init();
    version (ethernet)
    {
        import urt.driver.ethernet : eth_init;
        eth_init();
    }
    version (i2c)
    {
        import urt.driver.i2c : i2c_init;
        i2c_init();
    }
    version (wifi_radio)
    {
        import urt.driver.wifi : wifi_radio_init;
        wifi_radio_init();
    }
    version (wifi_sta)
    {
        import urt.driver.wifi : wifi_sta_init;
        wifi_sta_init();
    }
    version (wifi_ap)
    {
        import urt.driver.wifi : wifi_ap_init;
        wifi_ap_init();
    }
}

int main(string[] args)
{
    version (linux)
    {
        import driver.linux.system : ignore_sigpipe;
        ignore_sigpipe();

        foreach (a; args.length > 1 ? args[1 .. $] : null)
        {
            if (a == "--supervise")
            {
                import driver.linux.supervisor : run_supervisor;
                return run_supervisor(args);
            }
        }
    }

    // parse command line arguments
    bool interactive_mode = false;
    const(char)[] config_path = "conf/startup.conf";
    bool config_path_explicit = false;
    const(char)[] profile_path;
    for (size_t i = 1; i < args.length; ++i)
    {
        if (args[i] == "--interactive" || args[i] == "-i")
            interactive_mode = true;
        else if (args[i] == "--config" || args[i] == "-c")
        {
            if (i + 1 < args.length)
            {
                config_path = args[++i];
                config_path_explicit = true;
            }
        }
        else if (args[i] == "--profile-path")
        {
            if (i + 1 < args.length)
                profile_path = args[++i];
        }
    }

    version (Embedded) {}
    else if (interactive_mode)
    {
        version (Posix)
        {
            import urt.internal.sys.posix : isatty, STDIN_FILENO;
            if (!isatty(STDIN_FILENO))
                interactive_mode = false;
        }
        version (Windows)
        {
            import urt.internal.sys.windows : GetStdHandle, GetConsoleMode, STD_INPUT_HANDLE, DWORD;
            DWORD mode;
            if (GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), &mode) == 0)
                interactive_mode = false;
        }
    }

    bool stderr_redirected;
    version (Embedded) {}
    else if (interactive_mode)
    {
        version (Posix)
        {
            import urt.internal.sys.posix : isatty, STDERR_FILENO;
            stderr_redirected = !isatty(STDERR_FILENO);
        }
        version (Windows)
        {
            import urt.internal.sys.windows : GetStdHandle, GetConsoleMode, STD_ERROR_HANDLE, DWORD;
            DWORD mode;
            stderr_redirected = GetConsoleMode(GetStdHandle(STD_ERROR_HANDLE), &mode) == 0;
        }
    }

    // This sink exists before the command system does. The startup commands
    // replace it with managed streams and sinks as soon as they can.
    version (Embedded)
        set_bootstrap_log_sink(register_log_sink(&default_log_sink, null));
    else if (!interactive_mode || stderr_redirected)
        set_bootstrap_log_sink(register_log_sink(&stderr_log_sink, null));

    log_info("system", "OpenWatt build ", build_id);
    static if (reactor_files_supported)
    {
        if (!register_startup_files())
        {
            log_error("system", "could not register the startup filesystem");
            return -1;
        }
    }
    create_application();
    static if (reactor_files_supported)
        init_file_completions();
    if (profile_path && !g_app.override_profile_path(profile_path))
    {
        log_error("system", "Invalid profile path override: ", profile_path);
        return -1;
    }

    version (SoftwareWatchdogFeed)
    {
        watchdog_set_feed_request(() {
            g_app.post_event((MonoTime) { watchdog_feed(); }, getTime(), EventPriority.control);
        });
    }
    else
        g_app.register_heartbeat_handler((MonoTime) { watchdog_feed(); });

    debug_freeze(DebugFreeze.all);
    watchdog_init(5.seconds);

    Session startup_session = g_app.console.createSession!Session();

    static if (platform_system_config.length)
    {
        Array!char system_script;
        system_script ~= platform_system_config;
        if (!g_app.console.execute_script(startup_session, system_script.move))
            return -1;
    }

    BootConfiguration boot = { config_path, config_path_explicit, interactive_mode, stderr_redirected };
    static if (reactor_files_supported)
    {
        Fibre* boot_fibre;
        scope(exit) if (boot_fibre) free(boot_fibre);
    }
    bool boot_started;

    Indication booting = indicate(Gesture.booting);
    bool startup_pending;
    bool boot_applied;

    // stop the computer from sleeping while this application is running...
    set_system_idle_params(IdleParams.system_required);

    version (Embedded)
        log_info("system", "Entering main loop");

    ObjectRef!Session interactive_session;
    int exit_code;

    for (;;)
    {
        if ((!boot_started || boot.done) && reboot_pending())
            break;

        if (!boot_started && startup_session.is_idle())
        {
            boot_started = true;
            static if (reactor_files_supported)
            {
                if (!have_startup_files())
                {
                    log_error("system", "no root filesystem mounted by system.conf");
                    exit_code = -1;
                    break;
                }
                boot_fibre = alloc!Fibre(&BootConfiguration.run, &BootConfiguration.on_yield, &boot, 8192);
                if (!boot_fibre)
                {
                    log_error("system", "could not allocate the startup fibre");
                    exit_code = -1;
                    break;
                }
                boot_fibre.resume();
            }
            else
                BootConfiguration.run(&boot);
        }

        static if (reactor_files_supported)
        {
            if (boot.waiting && boot.waiting.ready())
            {
                boot.waiting = null;
                boot_fibre.resume();
            }
        }

        if (boot.done && !boot_applied)
        {
            static if (reactor_files_supported)
            {
                free(boot_fibre);
                boot_fibre = null;
            }
            if (boot.status < 0 ||
                (boot.combined_config.length && !g_app.console.execute_script(startup_session, boot.combined_config.move)))
            {
                exit_code = -1;
                break;
            }
            boot_applied = true;
            startup_pending = true;
        }

        // Handle expired timers, including the normal application heartbeat.
        MonoTime next_deadline = g_app.process_due();

        if (startup_pending && startup_session.is_idle())
        {
            startup_pending = false;
            finish_startup(startup_session, booting, interactive_mode, interactive_session);
            if (interactive_mode && !interactive_session)
            {
                log_error("system", "Interactive console session failed to start");
                exit_code = -1;
                break;
            }
        }
        else if (boot_applied && !startup_pending && interactive_mode &&
                 (!interactive_session || !interactive_session.attached()))
            break;

        // sleep until either the next timer deadline or an event fires.
        g_app.wait_for_wake(next_deadline);
        g_app.process_events();
    }

    watchdog_stop();

    static if (has_application_shutdown)
        shutdown_application();

    if (reboot_pending())
    {
        version (linux)
        {
            import driver.linux.system : exit_restart;
            return exit_restart;
        }
    }

    return exit_code;
}


private:

struct BootConfiguration
{
nothrow @nogc:
    const(char)[] config_path;
    bool config_path_explicit;
    bool interactive_mode;
    bool stderr_redirected;
    Array!char combined_config;
    int status;
    bool done;
    AwakenEvent waiting;

    static ResumeHandler on_yield(ref Fibre fibre, AwakenEvent event)
    {
        (cast(BootConfiguration*)fibre.user_data).waiting = event;
        return null;
    }

    static void run(void* context)
    {
        auto boot = cast(BootConfiguration*)context;
        boot.status = boot.load();
        boot.done = true;
    }

    int load()
    {
        // Config layering:
        //   1. process defaults - generated CLI commands
        //   2. system.conf      - the platform itself; always applies
        //   3. default.conf     - filesystem or built-in fallback when there is no startup.conf
        //      or startup.conf  - regular configuration (--config overrides path)
        //   4. user.conf        - personal overrides
        //   5. process session  - generated CLI commands

        version (BK7231N) enum bringup_available = has!"wifi_ap" && has!"inet" && has!"dhcp_server";
        else enum bringup_available = true;
        static if (bringup_available && __traits(compiles, import("default.conf")))
            static immutable default_conf = import("default.conf");
        else
            enum default_conf = "";

        // combine all layers
        bool loaded_configuration = platform_system_config.length != 0;

        version (Embedded) {}
        else
        {
            append_process_defaults(combined_config, !interactive_mode || stderr_redirected);
            if (interactive_mode)
                append_interactive_session_defaults(combined_config);
        }

        BootstrapConfigFiles config_files;

        // An explicit --config bypasses the boot guard.
        BootDecision decision;
        static if (reactor_files_supported)
            int newest_revision = config_path_explicit ? 0 : newest_config_revision(saved_config_file, config_files);
        else
            int newest_revision = config_path_explicit ? 0 : newest_config_revision(saved_config_file);
        bool has_startup = config_files.exists(config_path, config_path_explicit) || config_files.exists("startup.conf");
        if (!config_path_explicit)
            decision = boot_guard_begin(newest_revision, has_startup);
        char[] conf = null;
        bool using_saved_config = false;
        int revision = 0;
        Rung rung = Rung.startup;
        if (!config_path_explicit && decision.rung == Rung.saved)
        {
            static if (reactor_files_supported)
                conf = load_config_revision(saved_config_file, &valid_saved_config, decision.retire_revision,
                                            &revision, config_files);
            else
                conf = load_config_revision(saved_config_file, &valid_saved_config, decision.retire_revision, &revision);
            using_saved_config = conf !is null;
            if (using_saved_config)
                rung = Rung.saved;
        }
        if (conf is null && (config_path_explicit || decision.rung <= Rung.startup))
        {
            conf = config_files.load(config_path, config_path_explicit);
            if (conf is null && !config_path_explicit)
                conf = config_files.load("startup.conf");
        }
        if (conf is null)
            rung = Rung.defaults;
        if (!config_path_explicit)
            boot_guard_loaded(rung, revision);

        version (CoreDump)
        {
            import driver.esp32.crash : export_pending_crash_dump;
            export_pending_crash_dump();
        }

        if (conf is null && config_path_explicit)
            log_error("system", "config '", config_path, "' could not be loaded");

        static if (!platform_system_config.length)
        {
            char[] sys_conf = config_files.load("conf/system.conf");
            if (sys_conf !is null)
            {
                combined_config ~= sys_conf;
                combined_config ~= '\n';
                free(sys_conf);
                loaded_configuration = true;
            }
        }

        if (conf !is null)
        {
            if (using_saved_config)
                log_info("system", "using saved configuration '", saved_config_file, "'; startup script skipped");
            else if (newest_revision > 0 && decision.rung != Rung.saved)
                log_warning("system", "using startup.conf; the saved configuration is skipped by the boot guard");
            else static if (default_conf.length > 0)
                log_info("system", "using startup.conf from the filesystem; bring-up defaults skipped");
            combined_config ~= conf;
            combined_config ~= '\n';
            free(conf);
            loaded_configuration = true;
        }
        else if (!config_path_explicit)
        {
            if (decision.one_shot || (decision.rung == Rung.defaults && (newest_revision || has_startup)))
                log_warning("system", "boot guard: running bring-up defaults");
            char[] fallback_conf = config_files.load("conf/default.conf");
            if (fallback_conf is null)
                fallback_conf = config_files.load("default.conf");
            if (fallback_conf !is null)
            {
                log_info("system", "using default.conf from the filesystem");
                combined_config ~= fallback_conf;
                combined_config ~= '\n';
                free(fallback_conf);
                loaded_configuration = true;
            }
            else static if (default_conf.length > 0)
            {
                log_info("system", "using built-in default.conf");
                combined_config ~= default_conf;
                combined_config ~= '\n';
                loaded_configuration = true;
            }
        }

        char[] user_conf = decision.one_shot ? null : config_files.load("conf/user.conf");
        if (user_conf is null && !decision.one_shot)
            user_conf = config_files.load("user.conf");
        if (user_conf !is null)
        {
            combined_config ~= user_conf;
            combined_config ~= '\n';
            free(user_conf);
            loaded_configuration = true;
        }

        version (Embedded) {}
        else if (interactive_mode)
            activate_interactive_session(combined_config);

        if (!loaded_configuration)
        {
            log_error("system", "No configuration loaded (tried system.conf, ", config_path,
                      ", startup.conf, conf/default.conf, default.conf, user.conf)");
            if (!interactive_mode)
                return -1;
        }
        return 0;
    }
}

struct BootstrapConfigFiles
{
nothrow @nogc:
    bool exists(const(char)[] path, bool host_path = false)
    {
        static if (reactor_files_supported)
        {
            FileAttributes attributes;
            return await_file((ref FileRequest request)
                => fs.get_file_attributes(request, path, attributes, host_path)).succeeded();
        }
        else
            return file_exists(path);
    }

    char[] load(const(char)[] path, bool host_path = false)
    {
        static if (reactor_files_supported)
        {
            File file;
            if (!await_file((ref FileRequest request)
                => fs.open(request, file, path, FileOpenMode.ReadExisting, FileOpenFlags.None, host_path)))
                return null;
            scope(exit)
                await_file((ref FileRequest request)
                    => fs.close(request, file));

            ulong size;
            if (!await_file((ref FileRequest request)
                => fs.get_size(request, file, size)) || size > size_t.max)
                return null;
            auto buffer = alloc(cast(size_t)size);
            if (buffer is null && size != 0)
                return null;

            size_t total;
            while (total < buffer.length)
            {
                size_t bytes;
                if (!await_file((ref FileRequest request)
                    => fs.read_at(request, file, buffer[total .. $], total), bytes))
                {
                    free(buffer);
                    return null;
                }
                if (bytes == 0)
                    break;
                total += bytes;
            }
            return cast(char[])buffer[0 .. total];
        }
        else
            return cast(char[])load_file(path);
    }

    static if (reactor_files_supported)
    {
        alias Scan = Directory;

        Result stat(const(char)[] path, out FileAttributes attributes)
        {
            return await_file((ref FileRequest request)
                => fs.get_file_attributes(request, path, attributes));
        }

        Result remove(const(char)[] path)
        {
            return await_file((ref FileRequest request)
                => fs.delete_file(request, path));
        }

        Result rename(const(char)[] source, const(char)[] destination)
        {
            return await_file((ref FileRequest request)
                => fs.rename_file(request, source, destination));
        }

        Result open_scan(ref Scan directory, const(char)[] path, bool for_create)
        {
            if (path == ".")
                path = null;
            return await_file((ref FileRequest request)
                => for_create ? fs.open_for_create(request, directory, path) : fs.open(request, directory, path));
        }

        bool read_scan(ref Scan directory, out DirEntry entry)
        {
            bool end;
            return await_file((ref FileRequest request)
                => fs.read(request, directory, entry), end).succeeded() && !end;
        }

        void close_scan(ref Scan directory)
        {
            await_file((ref FileRequest request)
                => fs.close(request, directory));
        }
    }

}


void append_process_defaults(ref Array!char config, bool log_enabled)
{
    config ~= "/stream/console/add name=stderr input=none output=stderr\n";
    config ~= "/log/sink/add name=";
    config ~= default_log_sink_name;
    config ~= " stream=stderr format=text max-severity=info";
    if (!log_enabled)
        config ~= " disabled=true";
    config ~= '\n';
}

void append_interactive_session_defaults(ref Array!char config)
{
    config ~= "/stream/console/add name=stdio input=stdin output=stdout\n";
    config ~= "/console/session/add name=";
    config ~= default_console_session_name;
    version (Windows)
        config ~= " stream=stdio profile=windows history=.history disabled=true\n";
    else
        config ~= " stream=stdio profile=ansi history=.history disabled=true\n";
}

void activate_interactive_session(ref Array!char config)
{
    config ~= "/console/session/set ";
    config ~= default_console_session_name;
    config ~= " disabled=false\n";
}

void finish_startup(ref Session startup_session, ref Indication booting, bool interactive_mode, ref ObjectRef!Session interactive_session)
{
    g_app.console.destroy_session(startup_session);
    startup_session = null;
    end_indication(booting);
    retire_bootstrap_log_sink();

    // the boot config is the baseline; only post-boot mutations count as divergence
    g_app.config_dirty = false;

    version (AllocProfile)
    {
        import urt.mem.profile.log : alloc_profile_mark;
        alloc_profile_mark("boot-complete");
    }

    if (interactive_mode)
        interactive_session = Collection!Session().get(default_console_session_name);
}

void default_log_sink(void*, scope ref const LogMessage msg) nothrow @nogc
{
    import urt.io;
    writeln(format_log_text(msg));
    flush();
}

void stderr_log_sink(void*, scope ref const LogMessage msg) nothrow @nogc
{
    auto line = format_log_text(msg);
    version (Embedded)
    {}
    else
    {
        import urt.io;
        writeln_err(line);
    }
}
