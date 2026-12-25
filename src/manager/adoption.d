// Takes devices on. A backend does what its protocol needs before a device can be used, and a script then creates it, here and at every start.
module manager.adoption;

version (adoption):

import urt.array;
import urt.mem.temp : tconcat;
import urt.string;
import urt.time;
import urt.variant : Variant;

import manager : g_app;
import manager.base : append_config_value;
import manager.console.session : Session;
import manager.features : has;
import manager.plugin;

static if (has!"fs")
    import manager.fs;

nothrow @nogc:


enum adopted_path = "conf/adopt.d";

enum AdoptArg : ubyte
{
    code,
    network,
    address,
    via,
}

enum AdoptState : ubyte
{
    idle,
    connecting,
    saving,
    added,
}

enum AdoptError : ubyte
{
    none,
    unknown_kind,
    busy,
    missing_argument,
    bad_argument,
    bad_name,
    not_ready,
    not_found,
    wrong_code,
    refused,
    join_failed,
    no_answer,
    timeout,
    not_saved,
    failed,
}

struct AdoptArgs
{
    const(char)[][AdoptArg.max + 1] values;
    const(char)[] device;

nothrow @nogc:
    const(char)[] opIndex(AdoptArg arg) const pure
        => values[arg];
}

struct AdoptionBackend
{
    string name;
    ubyte needs;                // a bit for each AdoptArg
    ubyte accepts;
    ushort limit;               // seconds that connecting may take
    string script;              // %0 is the device's name, and the others are what the backend gives to adopt_connected()
    immutable(string)[] steps;
    AdoptError function(ref const AdoptArgs args) nothrow @nogc connect;
    void function() nothrow @nogc drop;
}

void register_adoption_backend(ref immutable AdoptionBackend backend)
{
    AdoptionModule.module_state.backends ~= &backend;
}

// A backend reports to these from connect() until it is dropped or has connected.
void adopt_step(ubyte step)
{
    with (AdoptionModule.module_state)
    {
        if (step != current_step)
            last_error = AdoptError.none;
        current_step = step;
    }
}

// It drops the backend later, not from inside this call. A device that was not found may be switched on yet, so the backend should go on looking for it.
void adopt_failed(AdoptError error)
    => AdoptionModule.module_state.fail(error);

// The name is for a device that was not given one.
void adopt_connected(const(char)[] name, scope const(char)[][] values...)
    => AdoptionModule.module_state.connected(name, values);


struct AdoptionModule
{
    mixin DeclareStaticModule!"adoption";
    static __gshared AdoptionModule module_state;
nothrow @nogc:

    Array!(immutable(AdoptionBackend)*) backends;
    immutable(AdoptionBackend)* backend;
    String device;
    AdoptState state;
    AdoptError last_error;
    ubyte current_step;

    AdoptError add(const(char)[] kind, ref const AdoptArgs args)
    {
        if (state == AdoptState.connecting || state == AdoptState.saving)
            return AdoptError.busy;
        if (args.device && (!valid_name(args.device) || g_app.find_device(args.device)))
            return AdoptError.bad_name;
        foreach (b; backends[])
        {
            if (b.name[] != kind)
                continue;
            foreach (i, value; args.values)
            {
                if (!value && b.needs & 1 << i)
                    return AdoptError.missing_argument;
                if (value && !((b.needs | b.accepts) & 1 << i))
                    return AdoptError.bad_argument;
            }
            backend = b;
            device = args.device.make_string();
            current_step = 0;
            last_error = AdoptError.none;
            state = AdoptState.connecting;
            const AdoptError error = b.connect(args);
            if (error)
                state = AdoptState.idle;
            else if (state == AdoptState.connecting)
                g_app.schedule(getTime() + b.limit.seconds, &on_limit);
            return last_error = error;
        }
        return AdoptError.unknown_kind;
    }

    void stop()
    {
        if (state != AdoptState.connecting)
            return;
        g_app.cancel(&on_limit);
        backend.drop();
        state = AdoptState.idle;
    }

    // Adds a command for each saved script, so that a bad one spoils only itself.
    static if (has!"fs")
    void load(ref Array!char config, void delegate() nothrow @nogc done)
    {
        _config = &config;
        _loaded = done;
        _request.callback = &on_entry;
        open(_request, _directory, adopted_path);
    }

private:
    MutableString!0 _script;
    static if (has!"fs")
    {
        String _path;
        FileRequest _request;
        FileTransfer _file;
        Directory _directory;
        DirEntry _entry;
        Array!char* _config;
        void delegate() nothrow @nogc _loaded;
    }

    void fail(AdoptError error)
    {
        last_error = error;
        if (error == AdoptError.not_found)
            return;
        g_app.cancel(&on_limit);
        g_app.schedule(getTime(), &on_limit);
    }

    void on_limit(MonoTime)
    {
        stop();
        if (!last_error)
            last_error = AdoptError.timeout;
    }

    void connected(const(char)[] name, scope const(char)[][] values)
    {
        g_app.cancel(&on_limit);
        if (!device)
            device = name.make_string();
        last_error = AdoptError.none;
        state = AdoptState.saving;
        _script.clear();
        expand(_script, backend.script, device[], values);
        static if (has!"fs")
        {
            _request.callback = &on_directory;
            create_directory(_request, adopted_path);
        }
        else
            run();
    }

    static if (has!"fs")
    {
        // it is usually there already, and saving tells whether it is
        void on_directory(ref FileRequest)
        {
            _path = tconcat(adopted_path, '/', device, ".conf").make_string();
            _file.callback = &on_saved;
            save_file(_file, _path[], _script[]);
        }

        void on_saved(ref FileTransfer transfer)
        {
            // the device has taken us on by now, so it is created even if it will be forgotten at the next start
            if (!transfer.result)
                last_error = AdoptError.not_saved;
            run();
        }

        void on_entry(ref FileRequest request)
        {
            if (!request.result && !_directory.is_open)
                return _loaded();
            if (!request.result || request.at_end)
            {
                _request.callback = &on_listed;
                return close(_request, _directory);
            }
            // the first call is for the open, and has no entry
            if (!_entry.is_directory && _entry.name[].ends_with(".conf") && valid_name(_entry.name[0 .. $ - 5]))
                *_config ~= tconcat(":run file=\"", adopted_path, '/', _entry.name, "\"\n");
            read(_request, _directory, _entry);
        }

        void on_listed(ref FileRequest)
        {
            _loaded();
        }
    }

    void run()
    {
        Session session = g_app.console.createSession!Session();
        g_app.console.execute_script(session, Array!char(_script[]));
        g_app.console.destroy_session(session);
        _script.clear();
        state = AdoptState.added;
    }
}


private:

// The name is a file's name too.
bool valid_name(const(char)[] name) pure
{
    foreach (c; name)
    {
        if (!c.is_alpha_numeric && c != '_' && c != '-')
            return false;
    }
    return name.length > 0 && name.length <= 32;
}

// Values can come from the device, so each becomes one quoted string.
void expand(ref MutableString!0 script, const(char)[] text, const(char)[] device, scope const(char)[][] values)
{
    for (size_t i = 0; i < text.length; ++i)
    {
        if (text[i] != '%')
        {
            script ~= text[i];
            continue;
        }
        const uint value = text[++i] - '0';
        append_config_value(script, Variant(value ? values[value - 1] : device));
    }
}

unittest
{
    assert(valid_name("matter_1a2b") && !valid_name("") && !valid_name("../x") && !valid_name("a b"));

    MutableString!0 script;
    const(char)[][2] values = [ "home", "x\" y=$z\\" ];
    expand(script, "/a/add name=%0 c=%1 d=%2\n", "lamp", values);
    assert(script[] == "/a/add name=\"lamp\" c=\"home\" d=\"x\\\" y=\\$z\\\\\"\n");
}
