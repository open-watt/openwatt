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

    import manager.config_revision : ConfigRevisions, max_revision_base, save_config_revision;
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
        ConfigSave* job = alloc!ConfigSave();
        if (!job)
        {
            session.write_line("out of memory; previous configuration revision retained");
            return null;
        }
        export_all(job.text);
        if (!valid_saved_config(job.text[]))
        {
            free(job);
            session.write_line("configuration export is invalid; previous revision retained");
            return null;
        }
        job.path = path.make_string();
        job.primary = path == saved_config_file;
        ConfigSaveCommand command = alloc!ConfigSaveCommand(session, job);
        if (!command)
        {
            free(job);
            session.write_line("out of memory; previous configuration revision retained");
            return null;
        }
        if (job.primary)
            g_app.config_dirty = false;
        ConfigSave.queue(job);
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
    {
        for (ConfigSave* job = g_config_saves; job; job = job.next)
        {
            if (job.primary)
                return true;
        }
    }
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
    struct ConfigSave
    {
    nothrow @nogc:
        @disable this(this);

        ConfigSaveCommand command;
        ConfigSave* next;
        MutableString!0 text;
        String path;
        ConfigRevisions io;
        Result result;
        bool secrets_failed;
        bool primary;
        bool done;

        static void queue(ConfigSave* job)
        {
            ConfigSave** link = &g_config_saves;
            while (*link)
                link = &(*link).next;
            *link = job;
            if (g_config_saves is job)
                advance();
        }

        static void advance()
        {
            import manager.secret : flush_secret_store;

            while (g_config_saves)
            {
                Result flushed;
                if (flush_secret_store(&g_config_saves.secrets_flushed, flushed) || g_config_saves.save(flushed))
                    return;
            }
        }

        void secrets_flushed(Result flushed)
        {
            if (!save(flushed))
                advance();
        }

        bool save(Result flushed)
        {
            secrets_failed = !flushed;
            result = flushed;
            if (!flushed)
            {
                finish();
                return false;
            }
            io.callback = &saved;
            save_config_revision(io, path[], text[]);
            return true;
        }

        void saved(ref ConfigRevisions io)
        {
            result = io.result;
            finish();
            advance();
        }

        void finish()
        {
            import manager.bootguard : boot_guard_config_saved;
            import manager.secret : drop_unused_secrets;

            g_config_saves = next;
            if (primary)
            {
                bool unsaved = config_unsaved();
                if (result)
                    boot_guard_config_saved();
                if (!unsaved)
                {
                    if (result)
                        drop_unused_secrets();
                    else
                        g_app.config_dirty = true;
                }
            }
            done = true;
            if (!command)
                free(&this);
        }
    }

    __gshared ConfigSave* g_config_saves;

    final class ConfigSaveCommand : CommandState
    {
    nothrow @nogc:

        this(Session session, ConfigSave* job)
        {
            super(session);
            _job = job;
            job.command = this;
        }

        ~this()
        {
            if (_job.done)
                free(_job);
            else
                _job.command = null;
        }

        override CommandCompletionState update()
        {
            if (!_job.done)
                return CommandCompletionState.in_progress;
            if (_job.secrets_failed)
                session.write_line("secret store could not be saved; previous configuration revision retained");
            else if (_job.result)
                session.write_line("saved configuration revision ", _job.io.revision, " to '", _job.path[], '.', _job.io.revision, "' (", _job.text.length, " bytes)");
            else
                session.write_line("failed to save configuration to '", _job.path[], "'");
            return CommandCompletionState.finished;
        }

        override void request_cancel()
        {
        }

    private:
        ConfigSave* _job;
    }
}
