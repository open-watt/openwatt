module manager.profile.registry;

version (profile):

import urt.array;
import urt.log;
import urt.map;
import urt.mem;
import urt.mem.temp : tconcat;
import urt.meta.nullable;
import urt.string;

import manager;
import manager.base : CompletionStatus;
import manager.console;
import manager.device;
import manager.element;
import manager.features : has;
import manager.plugin;
import manager.profile;

version (fs) import fs = manager.fs;

nothrow @nogc:


struct ProfileModule
{
    mixin DeclareStaticModule!"profile";
    static __gshared ProfileModule module_state;
nothrow @nogc:

    void init()
    {
        _profile_path = StringLit!"conf/profiles";
        g_app.console.register_command!(set_profile_path, "profile-path")("/system", &this);
        g_app.console.register_command!(device_add, "add")("/device", &this);
    }

    // Bindings and devices still borrow their profiles here, so the cache forgets them without freeing.
    void deinit()
    {
        _profiles.clear();
        _profile_path = String();
        _profile_path_overridden = false;
    }

    void set_profile_path(Session session, const(char)[] path)
    {
        if (_profile_path_overridden)
        {
            session.write_line("Profile path remains '", _profile_path, "' (command-line override)");
            return;
        }
        if (!apply_profile_path(path))
            session.write_line("Profile path must be set before profiles are loaded and cannot be empty");
    }

    bool override_profile_path(const(char)[] path)
    {
        if (!apply_profile_path(path))
            return false;
        _profile_path_overridden = true;
        return true;
    }

    // Shared profile registry: one parse per name, shared by every consumer.
    // Restarting objects release on shutdown and re-acquire on startup, binding
    // to the live parse with no file reload. continue_ while the profile loads.
    CompletionStatus acquire_profile(const(char)[] name, out Profile* profile)
    {
        const(char)[] basename = profile_basename(name);
        if (!basename)
        {
            writeWarning("Invalid profile name '", name, "': expected a basename");
            return CompletionStatus.error;
        }
        if (ProfileCacheEntry* e = basename in _profiles)
        {
            if (e.load)
                return CompletionStatus.continue_;
            if (!e.profile)
            {
                _profiles.remove(basename);
                return CompletionStatus.error;
            }
            ++e.refs;
            profile = e.profile;
            return CompletionStatus.complete;
        }

        static if (has!"fs")
        {
            if (_profile_path.empty || _profile_path.length >= MaxProfilePath)
            {
                writeWarning("Invalid profile path '", _profile_path, "'");
                return CompletionStatus.error;
            }
            ProfileLoad* load = alloc!ProfileLoad(basename, _profile_path[]);
            if (!load)
                return CompletionStatus.error;
            _profiles.insert(basename.make_string(), ProfileCacheEntry(null, 0, load));
            load.next_directory();
            return acquire_profile(basename, profile);
        }
        else
        {
            writeWarning("Profile '", basename, "' cannot be loaded without a filesystem");
            return CompletionStatus.error;
        }
    }

    void release_profile(Profile* profile)
    {
        if (profile is null)
            return;
        foreach (ref e; _profiles.values)
        {
            if (e.profile is profile)
            {
                if (e.refs != 0)
                    --e.refs;
                return;
            }
        }
    }

    CommandState device_add(Session session, const(char)[] id, const(char)[] _profile, Nullable!(const(char)[]) name, Nullable!(const(char)[]) model)
    {
        DeviceAdd state = alloc!DeviceAdd(session, id, _profile, name ? name.value : null, model ? model.value : null);
        if (state.update() < CommandCompletionState.finished)
            return state;
        free(state);
        return null;
    }

private:
    // Zero-ref profiles are retained: element descs and expressions
    // on surviving devices borrow the profile's string caches, so freeing needs
    // device-side ownership first. TODO: free when the last borrower dies.
    struct ProfileCacheEntry
    {
        Profile* profile;
        uint refs;
        ProfileLoad* load;
    }

    Map!(String, ProfileCacheEntry) _profiles;
    String _profile_path;
    bool _profile_path_overridden;

    bool apply_profile_path(const(char)[] path)
    {
        if (path.length == 0 || !_profiles.empty)
            return false;
        _profile_path = path.make_string();
        return true;
    }

    void finish_profile_load(ref ProfileLoad load)
    {
        const(char)[] basename = load.search.basename[];
        ProfileCacheEntry* e = basename in _profiles;
        // the cache may have been torn down, and refilled, while this load ran
        if (!e || e.load !is &load)
            return;
        e.load = null;
        ref ProfileSearch search = load.search;
        if (search.overflow)
            writeWarning("Profile catalogue contains a path longer than ", MaxProfilePath - 1, " bytes");
        else if (search.incomplete)
            writeWarning("Profile catalogue '", _profile_path, "' could not be searched completely");
        else if (!search.second.empty)
            writeWarning("Profile name '", basename, "' is ambiguous: ", search.first, " and ", search.second);
        else if (search.first.empty)
            writeWarning("Profile '", basename, "' was not found beneath '", _profile_path, "'");
        else if (!load.data)
            writeWarning("Profile '", search.first, "' could not be read");
        else
            e.profile = parse_profile(cast(const(char)[])load.data, basename);
    }
}


private:

final class DeviceAdd : CommandState
{
nothrow @nogc:

    ~this() {}

    this(Session session, const(char)[] id, const(char)[] profile, const(char)[] name, const(char)[] model)
    {
        super(session);
        _id = id.make_string();
        _profile = profile.make_string();
        _name = name.make_string();
        _model = model.make_string();
    }

    override CommandCompletionState update()
    {
        if (_cancelled)
            return CommandCompletionState.cancelled;

        // acquired for the device's lifetime; never released
        Profile* profile;
        CompletionStatus status = get_module!ProfileModule.acquire_profile(_profile[], profile);
        if (status == CompletionStatus.continue_)
            return CommandCompletionState.in_progress;
        if (status == CompletionStatus.error)
        {
            session.write_line("Failed to load profile '", _profile, "'");
            return CommandCompletionState.finished;
        }

        Device device = create_device_from_profile(*profile, _model[], _id[], _name[],
            (Device, Element* e, ref const ElementDesc desc, ubyte) {
                session.write_line("Element '", e.id, "' is protocol-coupled (", desc.kind, "); not allowed in a naked device profile");
                return FormatId.invalid;
            });
        if (!device)
            session.write_line("Failed to create device '", _id, "'");
        return CommandCompletionState.finished;
    }

    override void request_cancel()
    {
        _cancelled = true;
    }

private:
    String _id;
    String _profile;
    String _name;
    String _model;
    bool _cancelled;
}

enum MaxProfilePath = 1024;

struct ProfileSearch
{
nothrow @nogc:
    String basename;
    String first;
    String second;
    bool incomplete;
    bool overflow;

    // the target is never materialised; temp memory would not survive the traversal
    bool matches(const(char)[] name) const pure
        => name.length == basename.length + 5 &&
           name[0 .. basename.length] == basename[] &&
           name[basename.length .. $] == ".conf";

    void found(const(char)[] path)
    {
        if (first.empty)
            first = path.make_string();
        else if (second.empty)
            second = path.make_string();
    }
}

struct ProfileLoad
{
nothrow @nogc:
    @disable this(this);

    ProfileSearch search;
    void[] data;

    version (fs)
    {
        this(const(char)[] basename, const(char)[] root)
        {
            search.basename = basename.make_string();
            push(root, 0);
        }

        ~this()
        {
            free(data);
        }

        void next_directory()
        {
            if (!search.second.empty || _ends.empty)
                return finish_search();
            size_t start = _ends.length > 1 ? _ends[$ - 2] : 0;
            _length = _ends[$ - 1] - start;
            _path[0 .. _length] = _pending[start .. $];
            _depth = _depths[$ - 1];
            _pending.resize(start);
            _ends.pop_back();
            _depths.pop_back();
            _children.clear();
            _child_ends.clear();
            _request.callback = &directory_step;
            _step = Step.open;
            fs.open(_request, _directory, _path[0 .. _length]);
        }

    private:
        enum Step : ubyte { open, read, close }

        fs.FileRequest _request;
        fs.Directory _directory;
        fs.DirEntry _entry;
        fs.FileTransfer _transfer;
        Array!char _pending;
        Array!uint _ends;
        Array!ubyte _depths;
        Array!char _children;
        Array!uint _child_ends;
        size_t _length;
        char[MaxProfilePath] _path = void;
        ubyte _depth;
        Step _step;

        void push(const(char)[] path, ubyte depth)
        {
            _pending ~= path;
            _ends ~= cast(uint)_pending.length;
            _depths ~= depth;
        }

        void directory_step(ref fs.FileRequest request)
        {
            fs.Result result = request.result;
            final switch (_step)
            {
                case Step.open:
                    if (!result)
                    {
                        search.incomplete = true;
                        return next_directory();
                    }
                    _step = Step.read;
                    return fs.read(request, _directory, _entry);
                case Step.read:
                    if (!result)
                        search.incomplete = true;
                    if (!result || request.at_end || !search.second.empty)
                    {
                        _step = Step.close;
                        return fs.close(request, _directory);
                    }
                    consider(_entry);
                    return fs.read(request, _directory, _entry);
                case Step.close:
                    descend();
                    return next_directory();
            }
        }

        void consider(ref const fs.DirEntry entry)
        {
            if (entry.name == "." || entry.name == ".." || entry.name == ".git")
                return;
            // following a link can leave the catalogue root, or find the same file twice
            if (entry.is_symlink)
                return;
            if (entry.is_directory)
            {
                _children ~= entry.name;
                _child_ends ~= cast(uint)_children.length;
            }
            else if (search.matches(entry.name))
            {
                if (_length + 1 + entry.name.length >= MaxProfilePath)
                    search.overflow = true;
                else
                    search.found(tconcat(_path[0 .. _length], '/', entry.name));
            }
        }

        // a listing is closed before descending: littlefs has very few directory handles
        void descend()
        {
            foreach_reverse (i, end; _child_ends[])
            {
                const(char)[] name = _children[i ? _child_ends[i - 1] : 0 .. end];
                if (_length + 1 + name.length >= MaxProfilePath)
                    search.overflow = true;
                else if (_depth + 1 >= max_profile_depth)
                    search.incomplete = true;
                else
                {
                    push(_path[0 .. _length], cast(ubyte)(_depth + 1));
                    _pending ~= '/';
                    _pending ~= name;
                    _ends.back = cast(uint)_pending.length;
                }
            }
        }

        void finish_search()
        {
            if (!search.overflow && !search.incomplete && search.second.empty && !search.first.empty)
            {
                _transfer.callback = &profile_loaded;
                return fs.load_file(_transfer, search.first[]);
            }
            finish();
        }

        void profile_loaded(ref fs.FileTransfer transfer)
        {
            data = transfer.data;
            transfer.data = null;
            finish();
        }

        void finish()
        {
            get_module!ProfileModule.finish_profile_load(this);
            free(&this);
        }
    }
}

const(char)[] profile_basename(const(char)[] name) pure
{
    if (name.length >= 5 && name[$ - 5 .. $] == ".conf")
        name = name[0 .. $ - 5];
    if (name.length == 0)
        return null;
    foreach (c; name)
    {
        if (c == '/' || c == '\\' || c == '\0')
            return null;
    }
    return name;
}

version (fs)
    enum max_profile_depth = 8;

version (Embedded) {}
else version (fs)
unittest
{
    import urt.file : host_create_directory = create_directory, host_remove_directory = remove_directory;
    import driver.fs.host : host_backend;

    enum root = "profile_registry_test.tmp";
    assert(host_create_directory(root));
    assert(host_create_directory(root ~ "/a"));
    assert(host_create_directory(root ~ "/b"));
    assert(fs.mount_filesystem("catalogue", host_backend(root)));

    fs.FileTransfer file;
    fs.FileRequest request;
    void save(const(char)[] path, const(char)[] text)
    {
        fs.save_file(file, path, text);
        fs.process_file_completions(() => !file.pending);
        assert(file.result);
    }
    save("catalogue/a/same.conf", "parameters: first\n");
    save("catalogue/b/same.conf", "parameters: second\n");

    ProfileModule* profiles = get_module!ProfileModule;
    Profile* acquire()
    {
        Profile* profile;
        CompletionStatus status;
        fs.process_file_completions(() => (status = profiles.acquire_profile("same", profile)) != CompletionStatus.continue_);
        assert(status == CompletionStatus.complete);
        return profile;
    }
    void shut_down()
    {
        foreach (ref entry; registrations)
            if (entry.name == ProfileModule.ModuleName)
                entry.run(ModulePhase.deinit);
    }

    assert(profiles.override_profile_path("catalogue/a"));
    Profile* first = acquire();
    assert(first.get_parameters.front == "first");
    assert(acquire() is first);
    assert(!profiles.override_profile_path("catalogue/b"));

    // a file the parser gives up on never becomes a profile, whatever came before the bad line
    enum string indent = "                                 ";
    save("catalogue/a/deep.conf", "parameters: first\na:\n" ~ indent ~ "b:\n");
    Profile* deep;
    CompletionStatus failed;
    fs.process_file_completions(() => (failed = profiles.acquire_profile("deep", deep)) != CompletionStatus.continue_);
    assert(failed == CompletionStatus.error && !deep);
    fs.delete_file(request, "catalogue/a/deep.conf");
    fs.process_file_completions(() => !request.pending);
    assert(request.result);

    // a profile outlives the shutdown that forgets it, for whatever still borrows it
    shut_down();
    assert(first.get_parameters.front == "first");
    profiles.release_profile(first);
    assert(!profiles._profile_path_overridden);
    assert(profiles.override_profile_path("catalogue/b"));
    Profile* second = acquire();
    assert(second.get_parameters.front == "second");

    // a load still running at shutdown does not answer for the next application
    shut_down();
    assert(profiles.override_profile_path("catalogue/a"));
    Profile* stale;
    assert(profiles.acquire_profile("same", stale) == CompletionStatus.continue_);
    shut_down();
    assert(profiles.override_profile_path("catalogue/b"));
    Profile* third = acquire();
    assert(third.get_parameters.front == "second");
    fs.process_file_completions(() => !any_module_busy());
    shut_down();

    free(first);
    free(second);
    free(third);
    static immutable string[2] directories = ["catalogue/a", "catalogue/b"];
    foreach (directory; directories)
    {
        fs.delete_file(request, tconcat(directory, "/same.conf"));
        fs.process_file_completions(() => !request.pending);
        assert(request.result);
        fs.remove_directory(request, directory);
        fs.process_file_completions(() => !request.pending);
        assert(request.result);
    }
    assert(fs.unmount_filesystem("catalogue"));
    assert(host_remove_directory(root));
}
