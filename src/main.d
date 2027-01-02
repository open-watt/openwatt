module main;

import urt.array;
import urt.build : build_id;
import urt.driver.debugger : DebugFreeze, debug_freeze;
import urt.lifetime : move;
import urt.log;
import urt.mem;
import urt.string.format : tconcat;
import urt.system;
import urt.time;

import manager;
import manager.bootguard;
import manager.collection;
import manager.console.session : Session, default_console_session_name;
import manager.features : has;
import manager.panel : Gesture, Indication, end_indication, indicate;
import manager.plugin : has_application_shutdown;
import manager.log : default_log_sink_name, format_log_text,
                     retire_bootstrap_log_sink, set_bootstrap_log_sink;
import manager.saved_config : saved_config_file, valid_saved_config;

static if (has!"fs")
{
    import urt.result : Result;

    import manager.config_revision : ConfigRevisions, load_config_revision, newest_config_revision;
    import manager.fs : FileTransfer, load_file;
    import manager.secret : load_secret_store;
}

import driver.watchdog;

import driver.system : reboot_pending;

version (Embedded) version = ImportSystemConf;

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
    create_application();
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

    BootConfiguration boot;
    boot.config_path = config_path;
    boot.config_path_explicit = config_path_explicit;
    boot.interactive_mode = interactive_mode;
    boot.stderr_redirected = stderr_redirected;
    boot.start();

    Session startup_session = g_app.console.createSession!Session();
    Indication booting = indicate(Gesture.booting);

    // stop the computer from sleeping while this application is running...
    set_system_idle_params(IdleParams.system_required);

    version (Embedded)
        log_info("system", "Entering main loop");

    ObjectRef!Session interactive_session;
    bool applied;
    bool startup_pending;
    int exit_code;

    for (;;)
    {
        if (boot.done && !applied)
        {
            if (reboot_pending())
                break;
            applied = true;
            if (!boot.ok || (boot.combined_config.length && !g_app.console.execute_script(startup_session, boot.combined_config.move)))
            {
                exit_code = -1;
                break;
            }
            startup_pending = true;
        }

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

        version (BL618RadioProbe)
        {
            import urt.driver.bl618.wifi_probe : service_wifi_probe;
            service_wifi_probe();
        }
        version (BL618WifiTrace)
        {
            import urt.driver.bl618.wifi_trace : trace_checkpoint;
            trace_checkpoint(3);
        }
        // handle any expired timers (heartbeat-driven update() lives in here).
        MonoTime next_deadline = g_app.process_due();

        version (BL618WifiTrace) trace_checkpoint(4);
        if (boot.done && reboot_pending())
            break;

        if (applied && !startup_pending && interactive_mode && (!interactive_session || !interactive_session.attached()))
            break;

        // sleep until either the next timer deadline or an event fires.
        version (BL618WifiTrace) trace_checkpoint(5);
        g_app.wait_for_wake(next_deadline);
        version (BL618WifiTrace) trace_checkpoint(6);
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

// Config layering:
//   1. process defaults - generated CLI commands
//   2. system.conf      - the platform itself; always applies
//   3. default.conf     - filesystem or built-in fallback when there is no startup.conf
//      or startup.conf  - regular configuration (--config overrides path)
//   4. user.conf        - personal overrides
//   5. process session  - generated CLI commands
struct BootConfiguration
{
nothrow @nogc:
    @disable this(this);

    Array!char combined_config;
    const(char)[] config_path;
    bool config_path_explicit;
    bool interactive_mode;
    bool stderr_redirected;
    bool ok;
    bool done;

    void start()
    {
        version (Embedded) {}
        else
        {
            append_process_defaults(combined_config, !interactive_mode || stderr_redirected);
            if (interactive_mode)
                append_interactive_session_defaults(combined_config);
        }
        resume();
    }

private:
    // What a RouterBOARD's jacks are and what they do first, for the way the build drives its switch.
    static if (__traits(compiles, import("ports.conf")))
    {
        enum ports_conf = import("ports.conf");
        enum network_conf = import("network.conf");
    }
    else
    {
        enum ports_conf = "";
        enum network_conf = "";
    }

    version (HapAc2)
        static immutable system_conf = import("system.conf") ~ ports_conf ~ (has!"wifi_radio" ? "\n" ~ import("radios.conf") : "");
    else version (ImportSystemConf)
        static immutable system_conf = import("system.conf") ~ ports_conf;
    else
        enum system_conf = "";

    version (BK7231N) enum bringup_available = has!"wifi_ap" && has!"inet" && has!"dhcp_server";
    else version (BL618) enum bringup_available = has!"wifi_ap" && has!"inet" && has!"dhcp_server";
    else enum bringup_available = true;
    version (HapAc2)
        static immutable default_conf = import("default.conf") ~ network_conf ~ (has!"wifi_ap" && has!"bridge" ? "\n" ~ import("lan.conf") : "");
    else static if (bringup_available && __traits(compiles, import("default.conf")))
        static immutable default_conf = import("default.conf") ~ network_conf;
    else
        enum default_conf = "";

    enum Stage : ubyte { newest, startup, guard, saved, secrets, system, configuration, defaults, user, finish }

    static if (has!"fs")
    {
        ConfigRevisions revisions;
        FileTransfer file;
        const(char)[] fallback;
    }
    char[] text;
    char[] conf;
    BootDecision decision;
    int newest_revision;
    int revision;
    Stage stage;
    bool has_startup;
    bool using_saved_config;
    bool using_defaults;
    bool loaded_configuration;

    void resume()
    {
        for (;;)
        {
            Stage current = stage;
            stage = cast(Stage)(current + 1);
            final switch (current)
            {
                case Stage.newest:
                    static if (has!"fs")
                    {
                        if (config_path_explicit)
                            break;
                        revisions.callback = &revisions_done;
                        return newest_config_revision(revisions, saved_config_file);
                    }
                    else
                        break;

                case Stage.startup:
                    if (read(config_path, config_path_explicit ? null : "startup.conf"))
                        return;
                    break;

                case Stage.guard:
                    // An explicit --config bypasses the boot guard; it starts before any script is read.
                    has_startup = text !is null;
                    conf = take();
                    if (config_path_explicit)
                        break;
                    return boot_guard_read(&resume);

                case Stage.saved:
                    if (config_path_explicit)
                        break;
                    decision = boot_guard_begin(newest_revision, has_startup);
                    if (decision.rung > Rung.startup)
                    {
                        free(conf);
                        conf = null;
                    }
                    static if (has!"fs")
                    {
                        if (decision.rung == Rung.saved)
                            return load_config_revision(revisions, saved_config_file, &valid_saved_config, decision.retire_revision);
                    }
                    break;

                case Stage.secrets:
                    if (!config_path_explicit)
                        boot_guard_loaded(using_saved_config ? Rung.saved : conf ? Rung.startup : Rung.defaults, revision);
                    if (conf is null && config_path_explicit)
                        log_error("system", "config '", config_path, "' could not be loaded");
                    static if (has!"fs")
                    {
                        version (CoreDump)
                        {
                            import driver.esp32.crash : export_pending_crash_dump;
                            export_pending_crash_dump();
                        }
                        return load_secret_store(&secrets_ready);
                    }
                    else
                        break;

                case Stage.system:
                    static if (system_conf.length == 0)
                    {
                        if (read("conf/system.conf"))
                            return;
                    }
                    break;

                case Stage.configuration:
                    static if (system_conf.length > 0)
                        append(system_conf);
                    else
                        append(take());
                    if (conf !is null)
                    {
                        if (using_saved_config)
                            log_info("system", "using saved configuration '", saved_config_file, "'; startup script skipped");
                        else if (newest_revision > 0 && decision.rung != Rung.saved)
                            log_warning("system", "using startup.conf; the saved configuration is skipped by the boot guard");
                        else static if (default_conf.length > 0)
                            log_info("system", "using startup.conf from the filesystem; bring-up defaults skipped");
                        append(conf);
                        conf = null;
                        break;
                    }
                    if (config_path_explicit)
                        break;
                    using_defaults = true;
                    if (decision.one_shot || (decision.rung == Rung.defaults && (newest_revision || has_startup)))
                        log_warning("system", "boot guard: running bring-up defaults");
                    if (read("conf/default.conf", "default.conf"))
                        return;
                    break;

                case Stage.defaults:
                    if (!using_defaults)
                        break;
                    if (text !is null)
                    {
                        log_info("system", "using default.conf from the filesystem");
                        append(take());
                    }
                    else static if (default_conf.length > 0)
                    {
                        log_info("system", "using built-in default.conf");
                        append(default_conf);
                    }
                    break;

                case Stage.user:
                    if (!decision.one_shot && read("conf/user.conf", "user.conf"))
                        return;
                    break;

                case Stage.finish:
                    append(take());
                    version (Embedded) {}
                    else if (interactive_mode)
                        activate_interactive_session(combined_config);
                    ok = loaded_configuration || interactive_mode;
                    if (!loaded_configuration)
                        log_error("system", "No configuration loaded (tried system.conf, ", config_path, ", startup.conf, conf/default.conf, default.conf, user.conf)");
                    done = true;
                    return;
            }
        }
    }

    bool read(const(char)[] path, const(char)[] alternative = null)
    {
        static if (has!"fs")
        {
            file.callback = &file_done;
            fallback = alternative;
            load_file(file, path);
            return true;
        }
        else
            return false;
    }

    char[] take()
    {
        char[] taken = text;
        text = null;
        return taken;
    }

    void append(const(char)[] config)
    {
        if (config is null)
            return;
        combined_config ~= config;
        combined_config ~= '\n';
        loaded_configuration = true;
    }

    void append(char[] config)
    {
        append(cast(const(char)[])config);
        free(config);
    }

    static if (has!"fs")
    {
        void file_done(ref FileTransfer io)
        {
            if (io.result)
            {
                text = cast(char[])io.data;
                io.data = null;
            }
            else if (fallback)
            {
                const(char)[] path = fallback;
                fallback = null;
                return load_file(io, path);
            }
            resume();
        }

        void revisions_done(ref ConfigRevisions io)
        {
            if (stage == Stage.startup)
            {
                if (io.result)
                    newest_revision = io.revision;
                else
                    log_warning("system", "cannot list the saved configuration revisions");
            }
            else if (!io.result)
                log_error("system", "cannot read the saved configuration '", saved_config_file, "'");
            else if (io.data)
            {
                free(conf);
                conf = io.data;
                io.data = null;
                revision = io.revision;
                using_saved_config = true;
            }
            resume();
        }

        void secrets_ready(Result)
        {
            resume();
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
