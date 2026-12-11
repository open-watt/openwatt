module manager.saved_config;

import urt.log;
import urt.meta.nullable;
import urt.result;
import urt.string;
import urt.variant : Variant;

import manager;
import manager.base;
import manager.collection;
import manager.console.command : CommandCompletionState, CommandState;
import manager.console.session;
import manager.features : has;

static if (has!"fs")
{
    import urt.mem : alloc, free;

    import manager.config_revision : Persisted, max_revision_base;
}

nothrow @nogc:


enum saved_config_file = "conf/config.conf";

void export_all(ref MutableString!0 buf)
{
    import manager.system : hostname, hostname_explicit;

    if (hostname_explicit)
    {
        buf.append("/system/set-hostname hostname=");
        Variant value = Variant(hostname[]);
        append_config_value(buf, value);
        buf.append('\n');
    }

    static immutable string[3] phase_names = [ "Create", "Configure", "Enable" ];
    foreach (phase; 0 .. 3)
    {
        buf.append("\n# ", phase_names[phase], "\n");
        foreach (ref t; g_app.types.values)
        {
            if (!t.type_info.create)
                continue;
            foreach (obj; BaseCollection(t.type_info).values)
            {
                if (obj._typeInfo !is t.type_info || obj.flags & (ObjectFlags.dynamic | ObjectFlags.temporary) || obj._is_remote)
                    continue;
                final switch (phase)
                {
                    case 0:
                        buf.append(t.path, "/add name=", obj.name[], " disabled=true\n");
                        break;
                    case 1:
                        obj.export_config(buf, t.path);
                        break;
                    case 2:
                        if (!obj.disabled)
                            buf.append(t.path, "/set ", obj.name[], " disabled=false\n");
                        break;
                }
            }
        }
    }
}

void config_export(Session session)
{
    MutableString!0 buf;
    export_all(buf);
    session.write(buf[]);
}

CommandState config_save(Session session, Nullable!(const(char)[]) file)
{
    static if (has!"fs")
    {
        const(char)[] path = file ? file.value : saved_config_file;
        if (path.length > max_revision_base)
        {
            session.write_line("path too long; previous configuration revision retained");
            return null;
        }
        ConfigSaveCommand command = alloc!ConfigSaveCommand(session, path);
        if (!command)
        {
            session.write_line("out of memory; previous configuration revision retained");
            return null;
        }
        if (command.primary)
        {
            g_app.config_dirty = false;
            ++g_primary_saves;
        }
        import manager.secret : retry_secret_store;
        retry_secret_store();
        command.file.save();
        return command;
    }
    else
    {
        session.write_line("no filesystem; configuration not saved");
        return null;
    }
}


bool config_unsaved()
{
    static if (has!"fs")
        return g_app.config_dirty || g_primary_saves;
    else
        return g_app.config_dirty;
}

bool valid_saved_config(const(char)[] source)
{
    import manager.expression : parse_commands, free_script_command;
    const(char)[] error;
    auto commands = parse_commands(source, error);
    foreach (ref command; commands[])
        free_script_command(command);
    if (error)
        log_warning("config", "saved config failed to parse: ", error);
    return error is null;
}


private:

static if (has!"fs")
{
    __gshared uint g_primary_saves;

    final class ConfigSaveCommand : CommandState
    {
    nothrow @nogc:
        Persisted file;
        bool primary;

        ~this() {}

        this(Session session, const(char)[] path)
        {
            super(session);
            _path = path.make_string();
            primary = path == saved_config_file;
            file.path = _path[];
            file.produce = &produce;
            file.saved = &saved;
        }

        override CommandCompletionState update()
        {
            if (!_done)
                return CommandCompletionState.in_progress;
            if (file.result)
                session.write_line("saved configuration revision ", file.revision, " to '", _path[], '.', file.revision, "'");
            else
                session.write_line(_why ? _why : "failed to save the configuration", "; previous configuration revision retained");
            return CommandCompletionState.finished;
        }

        override void request_cancel()
        {
        }

    private:
        String _path;
        string _why;
        bool _done;

        bool produce(ref MutableString!0 text)
        {
            import manager.secret : secret_store_saved;

            if (!secret_store_saved())
                _why = "secret store could not be saved";
            else
            {
                export_all(text);
                if (valid_saved_config(text[]))
                    return true;
                _why = "configuration export is invalid";
            }
            return false;
        }

        void saved(Result result)
        {
            import manager.bootguard : boot_guard_config_saved;

            _done = true;
            if (!primary)
                return;
            --g_primary_saves;
            if (result)
                boot_guard_config_saved();
            else
                g_app.config_dirty = true;
        }
    }
}
