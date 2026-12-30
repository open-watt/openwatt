module manager;

import urt.array;
import urt.attribute : critical;
import urt.conv : parse_float;
import urt.driver.timer_queue : TimerQueue, next_periodic_deadline;
import urt.lifetime : move;
import urt.log : writeWarning;
import urt.map;
import urt.mem;
import urt.mem.freelist : FreeList;
import urt.mem.reclaim;
import urt.mem.temp : tconcat, tformat;
import urt.meta.enuminfo : VoidEnumInfo;
import urt.result : StringResult;
import urt.si.quantity;
import urt.si.unit;
import urt.string;
import urt.sync.mpsc;
import urt.time;
import urt.traits : is_enum, Unqual;
import urt.variant;

import manager.base : CompletionStatus;
import manager.binding;
import manager.collection;
import manager.component;
import manager.console;
import manager.device;
import manager.element;
import manager.features : has;
import manager.id;
import manager.plugin;
import manager.reactor;
import manager.profile : Profile, parse_profile;
import manager.secret;
import manager.signal;
import manager.saved_config;
import manager.system;

version (fs) import fs = manager.fs;

nothrow @nogc:


enum AuthResult : ubyte
{
    accepted,
    unknown_user,
    wrong_password,
    no_service_access,
}

alias AuthCallback = void delegate(AuthResult result, const(char)[] profile) nothrow @nogc;

alias IntrinsicFunction = Variant function(Variant[] args) nothrow @nogc;

alias TimerHandler      = void delegate(MonoTime scheduled) nothrow @nogc;
alias EventHandler      = void delegate(MonoTime when) nothrow @nogc;
alias WallclockHandler  = void delegate(Duration delta) nothrow @nogc;
alias HeartbeatHandler  = void delegate(MonoTime now) nothrow @nogc;
alias DoorbellHandler   = void function(MonoTime now) nothrow @nogc;

enum EventPriority : ubyte
{
    control,
    bulk,
}

struct ElementLink
{
nothrow @nogc:

    bool resolved() const pure
        => !a.dangling && a.elem !is null && !b.dangling && b.elem !is null;

    void resolve()
    {
        a.elem.subscribe(&element_updated);
        b.elem.subscribe(&element_updated);
        Element* from = a.elem, to = b.elem;
        if (b.elem.last_update > a.elem.last_update)
        {
            from = b.elem;
            to = a.elem;
        }
        else if (a.elem.last_update == b.elem.last_update)
            return;
        if (!can_write(to))
        {
            // the computed side is authoritative even when its value is older
            Element* t = from;
            from = to;
            to = t;
            if (!can_write(to) || from.last_update == SysTime.init)
                return;
        }
        Variant value = from.value;
        to.value(value, from.last_update);
    }

    void unlink()
    {
        if (resolved)
        {
            a.elem.unsubscribe(&element_updated);
            b.elem.unsubscribe(&element_updated);
        }
        a.release();
        b.release();
    }

    void element_updated(ref const SampleUpdate update)
    {
        if (propagating || !update.value_ready)
            return;
        propagating = true;
        Element* dest;
        if (update.element is a.elem)
            dest = b.elem;
        else if (update.element is b.elem)
            dest = a.elem;
        // deliver unless the destination already holds this exact update; this breaks
        // propagation cycles (deferred delivery outlives `propagating`, but a value
        // that lapped a link mesh arrives equal) without eating legitimate
        // same-timestamp value changes
        if (dest && can_write(dest) &&
            (dest.last_update < update.timestamp ||
             (dest.last_update == update.timestamp && dest.value != update.value)))
            dest.value(update.value, update.timestamp, &element_updated);
        propagating = false;
    }

    // computed elements propagate out but never accept writes in, except from
    // the alias link that is itself the element's computation
    bool can_write(const Element* dest) const pure
        => alias_link || dest.sampling_mode != SamplingMode.dependent;

private:
    private struct Endpoint
    {
    nothrow @nogc:
        union
        {
            Element* elem;
            String _path;
            size_t _ptr;
        }

        bool dangling() const pure
            => (_ptr & 1) != 0;

        void set_element(Element* e)
        {
            elem = e;
        }

        void set_path(String path)
        {
            _path = path;
            assert((_ptr & 1) == 0);
            _ptr |= 1;
        }

        String path() const pure
        {
            size_t p = _ptr ^ 1;
            return *cast(String*)&p;
        }

        void release()
        {
            if (dangling)
            {
                _ptr ^= 1;
                _path = null;
            }
        }
    }

    Endpoint a;
    Endpoint b;
    bool propagating;
    bool alias_link;

    void attach(Element* e, bool is_a)
    {
        Endpoint* ep = is_a ? &a : &b;
        if (!ep.dangling)
            return;
        ep.release();
        ep.set_element(e);
        if (resolved)
            resolve();
    }
}

// Links two component subtrees by path prefix: one speculative ElementLink per relative
// element path (union of both sides), dangling sides bind through the normal path machinery.
struct ComponentLink
{
nothrow @nogc:

    String a_prefix;
    String b_prefix;
    Map!(String, ElementLink*) children;

    void populate()
    {
        auto commit = open_commit();
        char[256] rel = void;
        if (Component c = resolve_global_component(a_prefix[]))
            walk(c, rel, 0, true);
        if (Component c = resolve_global_component(b_prefix[]))
            walk(c, rel, 0, false);
    }

    // an element AT a prefix proves that prefix is not a component: the pair is the
    // component-to-element mismatch link_add refuses when both sides resolve up front
    bool mismatched(const(char)[] path) const pure
        => path == a_prefix[] || path == b_prefix[];

    void element_created(const(char)[] path, Element* e)
    {
        // nested links (`dev.a` <-> `dev.a.b`) put a path under both prefixes
        if (under_prefix(path, a_prefix[]))
            ensure_child(path[a_prefix.length + 1 .. $], e, true);
        if (under_prefix(path, b_prefix[]))
            ensure_child(path[b_prefix.length + 1 .. $], e, false);
    }

private:

    static bool under_prefix(const(char)[] path, const(char)[] prefix) pure
        => path.length > prefix.length + 1 && path[0 .. prefix.length] == prefix[] && path[prefix.length] == '.';

    void walk(Component c, ref char[256] buf, size_t len, bool is_a)
    {
        foreach (Element* e; c.elements)
        {
            size_t l = append_id(buf, len, e.id[]);
            if (l <= buf.length)
                ensure_child(buf[0 .. l], e, is_a);
        }
        foreach (Component sub; c.components)
        {
            size_t l = append_id(buf, len, sub.id[]);
            if (l <= buf.length)
                walk(sub, buf, l, is_a);
        }
    }

    static size_t append_id(ref char[256] buf, size_t len, const(char)[] id)
    {
        if (len)
        {
            if (len < buf.length)
                buf[len] = '.';
            ++len;
        }
        if (len + id.length <= buf.length)
            buf[len .. len + id.length] = id[];
        return len + id.length;
    }

    // the concrete element is threaded through rather than resolved by path: during
    // device materialisation elements notify before the device is registered, so
    // global path resolution cannot see them
    void ensure_child(const(char)[] rel, Element* e, bool is_a)
    {
        if (ElementLink** l = rel in children)
        {
            (*l).attach(e, is_a);
            return;
        }
        char[256] fa = void, fb = void;
        const(char)[] a_path = make_full(fa, a_prefix[], rel);
        const(char)[] b_path = make_full(fb, b_prefix[], rel);
        if (!a_path || !b_path)
            return;
        Element* ae = is_a ? e : resolve_global_element(a_path);
        Element* be = is_a ? resolve_global_element(b_path) : e;
        ElementLink* link = g_app.create_link(ae, a_path, be, b_path);
        children.insert(rel.make_string(), link);
    }

    static const(char)[] make_full(ref char[256] buf, const(char)[] prefix, const(char)[] rel)
    {
        size_t len = prefix.length + 1 + rel.length;
        if (len > buf.length)
            return null;
        buf[0 .. prefix.length] = prefix[];
        buf[prefix.length] = '.';
        buf[prefix.length + 1 .. len] = rel[];
        return buf[0 .. len];
    }
}

__gshared Application g_app = null;

Application create_application()
{
    return alloc!Application();
}

// Main-loop work any context may ask for: a ring sets the doorbell's bit, and the next flush runs its handler once, in its
// priority's phase. Nothing is queued, so a ring is never refused; a handler that stops short rings again.
ubyte register_doorbell(DoorbellHandler handler, EventPriority priority)
    => g_doorbells.register(handler, priority);

void ring(ubyte doorbell)
{
    if (g_doorbells.ring(doorbell) && g_app)
        g_app._wake_event.set();
}

version (unittest)
void flush_doorbells()
{
    MonoTime now = getTime();
    g_doorbells.answer(g_doorbells.take(), (DoorbellHandler handler, ubyte) { handler(now); });
}

// in an ISR; true when it woke a task of higher priority than the one it interrupted
@critical bool ring_from_isr(ubyte doorbell)
    => g_doorbells.ring(doorbell) && g_app && g_app._wake_event.set_from_isr();

static if (has_application_shutdown)
void shutdown_application()
{
    MonoTime deadline = getTime() + 5.seconds;
    while (any_module_busy() && getTime() < deadline)
    {
        MonoTime next = g_app.process_due();
        g_app.wait_for_wake(next < deadline ? next : deadline);
        g_app.process_events();
    }
    run_module_phase(ModulePhase.deinit);

    free(g_app);

    version (AllocTracking)
    {
        import urt.log : writeDebug;
        import urt.mem.profile.record : alloc_print_live;
        writeDebug("Allocation tracker: leak dump after application teardown");
        alloc_print_live((const(char)[] line) { writeDebug(line); });
    }
}

Mod* get_module(Mod)()
    => &Mod.module_state;

// Handle for an `element:` signal subscription owned by the Application.
private final class ElementSignalSub : SignalSub
{
nothrow @nogc:
    SignalSink sink;
    String path;
    Element* element;

    override ISignalProvider provider()
        => signal_provider(g_app);

    final void on_change(ref const SampleUpdate update)
    {
        if (update.element !is element || !update.value_ready)
            return;
        SignalEvent ev = { source: path[] };
        ev.value = update.value;
        sink(getTime(), ev);
    }
}

final class Application
{
nothrow @nogc:

    struct RegisteredType
    {
        const(CollectionTypeInfo)* type_info;
        const(char)[] path;
    }

    String name;

    Console console;
    Map!(String, IntrinsicFunction) intrinsic_functions;
    Map!(String, ISignalProvider) signal_providers;

    DeviceTable devices;

    uint update_rate_hz = 20;

    ref const(String) profile_path() const pure
        => _profile_path;

    Array!(ElementLink*) links;
    Array!(ComponentLink*) component_links;

    // a link whose paths both failed to resolve: element or component intent is
    // decided by the first element that appears at (element) or under (component)
    // either path
    struct UndecidedLink
    {
        String a;
        String b;
    }
    Array!UndecidedLink undecided_links;

    Map!(String, RegisteredType) types;

    bool config_dirty;

    // database...

    this()
    {
        import urt.mem;

        assert(!g_app, "Application already created!");
        g_app = this;

        import urt.mem.pagepool : page_pool_wake_hook;

        bool reclaimer_registered = register_reclaimer(&reclaim_element_history, 32, false);
        debug assert(reclaimer_registered, "element history reclaimer registration failed");

        bool reactor_ok = _wake_event.init();
        g_priority_events.init();
        g_bulk_events.init();
        g_pages_freed = register_doorbell(&pages_freed, EventPriority.control);
        page_pool_wake_hook(&note_pages_freed);

        import urt.time : subscribe_clock_change;
        subscribe_clock_change(&notify_wallclock_change);

        register_enum!Boolean();
        register_bitfield!ObjectFlags();
        register_enum!HashFunction();

        register_signal_provider(StringLit!"element", signal_provider(this));

        foreach (ref intrinsic; builtin_intrinsics)
            register_intrinsic(intrinsic.name, intrinsic.call);

        console = Console(this, StringLit!"console");

        console.set_prompt(StringLit!"> ");

        apply_factory_hostname();

        console.register_command!log_level("/system", this);
        console.register_command!set_hostname("/system", this);
        console.register_command!(get_hostname, "hostname")("/system", this);
        console.register_command!(set_update_rate, "update-rate")("/system", this);
        console.register_command!(set_profile_path, "profile-path")("/system", this);
        console.register_command!uptime("/system", this);
        console.register_command!sysinfo("/system", this);
        console.register_command!(show_time, "time")("/system", this);
        console.register_command!sleep("/system", this);
        console.register_command!reboot("/system", this);

        console.register_command!(config_export, "export")("/system/config", this);
        console.register_command!(config_save, "save")("/system/config", this);

        version (fs)
        {
            console.register_command!(fs_format, "format")("/system/fs", this);
            version (Tiny) {} else
                console.register_command!(fs_mount, "mount")("/system/fs", this);
            console.register_command!(fs_info, "info")("/system/fs", this);
            console.register_command!(fs_write, "write")("/system/fs", this);
            console.register_command!(fs_read, "read")("/system/fs", this);
            console.register_command!(fs_ls, "ls")("/system/fs", this);
            console.register_command!(fs_rm, "rm")("/system/fs", this);
        }

        version (AllocTracking)
        {
            console.register_command!(alloc_stats_cmd, "stats")("/system/alloc", this);
            console.register_command!(alloc_mark_cmd, "mark")("/system/alloc", this);
            console.register_command!(alloc_leaks_cmd, "leaks")("/system/alloc", this);
        }

        version (AllocProfile)
        {
            console.register_command!(alloc_profile_cmd, "profile")("/system/alloc", this);
            console.register_command!(alloc_reset_cmd, "reset")("/system/alloc", this);
            console.register_command!(alloc_log_cmd, "log")("/system/alloc", this);
            console.register_command!(alloc_mark_point_cmd, "mark-point")("/system/alloc", this);
        }

        register_type(&device_type_info, "/device");

        console.register_command!(device_add, "add")("/device", this);
        console.register_command!(device_print, "print")("/device", this);
        console.register_command!(element_set, "set")("/element", this);
        console.register_command!(link_add, "add")("/element/link", this);
        console.register_command!(link_print, "print")("/element/link", this);

        console.register_collection!Secret();
        console.register_collection!ProtocolBinding();

        import manager.sample.codec : register_builtin_encodings;
        register_builtin_encodings();

        run_module_phase(ModulePhase.pre_init);

        run_module_phase(ModulePhase.init);

        run_module_phase(ModulePhase.post_init);

        console.freeze();

        if (!reactor_ok)
        {
            import urt.log : writeError;
            import urt.system : abort;
            writeError("reactor initialisation failed");
            abort();
        }

        import manager.stats : create_system_device;
        devices.node = node_id();
        create_system_device();

        MonoTime now = getTime();
        schedule(now, &tick);
        schedule(now + 1.seconds, &heartbeat);
    }

    ~this()
    {
        import manager.sample.codec : clear_encoding_registry;
        import urt.mem.pagepool : page_pool_wake_hook;
        import urt.time : unsubscribe_clock_change;
        page_pool_wake_hook(null);
        clear_encoding_registry();
        unregister_reclaimer(&reclaim_element_history);
        unsubscribe_clock_change(&notify_wallclock_change);
        while (auto timer = _timers.pop_due(ulong.max))
            _timer_pool.free(timer);
        _wake_event.destroy();
        g_app = null;
    }

    void set_update_rate(Session, Quantity!(uint, Hertz) rate)
    {
        uint hz = rate.value;
        update_rate_hz = hz < 1 ? 1 : (hz > 1000 ? 1000 : hz);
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

    bool validate_login(const(char)[] username, const(char)[] password, const(char)[] service, scope AuthCallback callback)
    {
        if (auto secret = Collection!Secret().get(username[]))
        {
            if (secret.validate_password(password))
            {
                String profile;
                if (secret.allow_service(service, &profile))
                    callback(AuthResult.accepted, profile[]);
                else
                    callback(AuthResult.no_service_access, null);
                return true;
            }
            else
                callback(AuthResult.wrong_password, null);
            return true;
        }

        // TODO: request auth from RADIUS servers, etc...

        return false;
    }

    Device find_device(const(char)[] device_id, ulong peer_id = 0) pure
        => peer_id ? devices.find(device_id, peer_id) : devices.resolve(device_id);

    Component find_component(const(char)[] name, ulong peer_id = 0) pure
    {
        const(char)[] device_name = name.split!'.';
        if (Device d = find_device(device_name, peer_id))
            return name.empty ? d : d.find_component(name);
        return null;
    }

    Element* find_element(const(char)[] name, ulong peer_id = 0) pure
    {
        const(char)[] device_name = name.split!'.';
        if (Device d = find_device(device_name, peer_id))
            return name.empty ? null : d.find_element(name);
        return null;
    }

    // Collect every element whose full data-model path matches `pattern`.
    // '*'/'?' wildcards match anywhere in the dotted path ('*' spans segment
    // boundaries): "device.*.element", "dev*.*.voltage*", "*", etc.
    //
    // TODO: consolidate the HTTP API's element wildcard here. apps.api's
    // collect_with_wildcard / collect_elements_from_component use *segment*
    // semantics ('*' matches exactly one path segment, recursing) rather than
    // the whole-path glob below. Unifying on this would be a behaviour change
    // for existing API clients, so it needs a deliberate decision first.
    Array!(Element*) find_elements(const(char)[] pattern, bool case_insensitive = false)
    {
        Array!(Element*) result;
        find_elements(pattern, result, case_insensitive);
        return result;
    }

    void find_elements(const(char)[] pattern, ref Array!(Element*) result, bool case_insensitive = false)
    {
        import urt.string : wildcard_match;

        bool wild = pattern.findFirst('*') != pattern.length || pattern.findFirst('?') != pattern.length;
        if (!wild)
        {
            if (Element* e = find_element(pattern))
                result ~= e;
            return;
        }

        MutableString!0 path;
        void walk(Component c)
        {
            size_t reset = path.length;
            scope(exit) path.erase(reset, path.length - reset);
            if (reset)
                path ~= '.';
            path ~= c.id[];

            foreach (Element* e; c.elements)
            {
                size_t e_reset = path.length;
                scope(exit) path.erase(e_reset, path.length - e_reset);
                path.append('.', e.id[]);
                if (wildcard_match(pattern, path[], false, case_insensitive))
                    result ~= e;
            }

            foreach (Component child; c.components)
                walk(child);
        }

        foreach (device; devices.values)
            walk(device);
    }

    void register_type(const(CollectionTypeInfo)* type_info, const(char)[] path)
    {
        assert(type_info.type !in types, "Type already registered!");
        types.insert(type_info.type, RegisteredType(type_info, path));
    }

    void register_heartbeat_handler(HeartbeatHandler handler)
    {
        _heartbeat_handlers ~= handler;
    }

    void register_enum(E)()
        if (is_enum!E)
    {
        static assert(is(E == Unqual!E), "Enum type must not be qualified!");

        import urt.meta.enuminfo : enum_info;
        import manager.sample : register_enum_info;
        import manager.value : type_for;

        // Reuse the name bytes already stored in the property type label (enum_Foo or bf_Foo).
        enum label = type_for!E;
        enum prefix_length = label.length - E.stringof.length;
        static assert(label[prefix_length .. $] == E.stringof);
        enum name = StringLit!label.ptr + prefix_length;
        register_enum_info(name[0 .. E.stringof.length], enum_info!E.make_void(), false);
    }

    void register_bitfield(E)()
        if (is_enum!E)
    {
        import urt.meta.enuminfo : is_bitfield_enum;
        static assert(is_bitfield_enum!E, E.stringof ~ " must be declared @bitfield");
        register_enum!E();
    }

    void register_intrinsic(String identifier, IntrinsicFunction func)
    {
        assert(identifier[] !in intrinsic_functions, "Intrinsic function already registered!");
        intrinsic_functions.insert(identifier.move, func);
    }

    void register_signal_provider(String scheme, ISignalProvider provider)
    {
        assert(scheme[] !in signal_providers, "Signal provider already registered!");
        signal_providers.insert(scheme.move, provider);
    }

    ISignalProvider find_signal_provider(const(char)[] scheme)
    {
        if (ISignalProvider* p = scheme in signal_providers)
            return *p;
        return ISignalProvider.init;
    }

    // The Application is the built-in `element:` signal provider (the `@` sentinel maps to it).
    StringResult validate(ref const SignalUri uri) const
    {
        if (uri.body.length == 0)
            return StringResult("element signal needs an element path");
        return StringResult.success;   // whether the element exists yet is a subscribe-time concern
    }

    StringResult subscribe(ref const SignalUri uri, SignalSink sink, out SignalSub handle)
    {
        if (uri.body.length == 0)
            return StringResult("element signal needs an element path");

        Element* e = find_element(uri.body);
        if (!e)
            return StringResult(tconcat("element not found: ", uri.body));

        ElementSignalSub s = alloc!ElementSignalSub();
        s.sink = sink;
        s.path = uri.body.make_string();
        s.element = e;
        e.subscribe(&s.on_change);
        handle = s;
        return StringResult.success;
    }

    void unsubscribe(SignalSub handle)
    {
        ElementSignalSub s = cast(ElementSignalSub)cast(void*)handle;
        if (s.element)
            s.element.unsubscribe(&s.on_change);
        free(s);
    }

    SysTime next_run(SignalSub handle) const
        => SysTime();

    // MAIN THREAD ONLY; off-thread/ISR callers post a message to schedule a new event
    void schedule(MonoTime when, TimerHandler handler)
    {
        auto timer = _timer_pool.alloc();
        timer.deadline = when.ticks;
        timer.handler = handler;
        _timers.insert(*timer);
    }

    uint cancel(TimerHandler handler, uint count = 1)
    {
        static struct CancelTimer
        {
            TimerHandler handler;
            ReactorTimerPool* pool;

            bool matches(ref ReactorTimer timer) nothrow @nogc
                => timer.handler is handler;

            void dispose(ReactorTimer* timer) nothrow @nogc
                => pool.free(timer);
        }

        auto cancellation = CancelTimer(handler, &_timer_pool);
        return _timers.remove_matching(cancellation, count);
    }

    MonoTime process_due()
        => process_due(getTime().ticks);

    private MonoTime process_due(ulong now)
    {
        while (auto timer = _timers.pop_due(now))
        {
            auto handler = timer.handler;
            auto scheduled = MonoTime(timer.deadline);
            _timer_pool.free(timer);
            version (BL618WifiTrace)
            {
                import urt.driver.bl618.wifi_trace : trace_checkpoint, trace_timer_handler;
                trace_timer_handler(cast(const(void)*)handler.funcptr);
            }
            handler(scheduled);
            version (BL618WifiTrace) trace_checkpoint(3);
        }
        return MonoTime(_timers.deadline());
    }

    void subscribe_wallclock_change(WallclockHandler h)
    {
        _wallclock_handlers ~= h;
    }

    void unsubscribe_wallclock_change(WallclockHandler h)
    {
        foreach (i, hh; _wallclock_handlers)
        {
            if (hh is h)
            {
                _wallclock_handlers.removeSwapLast(i);
                return;
            }
        }
    }

    void notify_wallclock_change(long delta_ns)
    {
        Duration delta = delta_ns.nsecs;
        foreach (h; _wallclock_handlers)
            h(delta);
    }

    bool post_event(EventHandler handler, MonoTime when, EventPriority priority = EventPriority.control)
        => enqueue_event(handler, when, priority, true);

    // Foreign producer callbacks use this form when entering the logger on an
    // overflow would recurse into the producer that is being marshalled.
    bool try_post_event(EventHandler handler, MonoTime when, EventPriority priority = EventPriority.control)
        => enqueue_event(handler, when, priority, false);

    bool post_event_from_isr(EventHandler handler, EventPriority priority = EventPriority.control)
    {
        bool queued;
        return post_event_from_isr(handler, priority, queued);
    }

    bool post_event_from_isr(EventHandler handler, EventPriority priority, out bool queued)
    {
        import urt.atomic : atomicFetchAdd, atomicFetchSub, MemoryOrder;

        final switch (priority)
        {
            case EventPriority.control:
                atomicFetchAdd!(MemoryOrder.relaxed)(_priority_events_posted, 1);
                queued = g_priority_events.enqueue(PendingEvent(handler, MonoTime.init));
                if (!queued)
                {
                    atomicFetchSub!(MemoryOrder.relaxed)(_priority_events_posted, 1);
                    atomicFetchAdd!(MemoryOrder.relaxed)(_priority_event_overflows, 1);
                }
                break;
            case EventPriority.bulk:
                atomicFetchAdd!(MemoryOrder.relaxed)(_bulk_events_posted, 1);
                queued = g_bulk_events.enqueue(PendingEvent(handler, MonoTime.init));
                if (!queued)
                {
                    atomicFetchSub!(MemoryOrder.relaxed)(_bulk_events_posted, 1);
                    atomicFetchAdd!(MemoryOrder.relaxed)(_bulk_event_overflows, 1);
                }
                break;
        }

        bool higher_priority_task_woken = _wake_event.set_from_isr();
        return higher_priority_task_woken;
    }

    void wait_for_wake(MonoTime deadline)
    {
        MonoTime now = getTime();
        if (deadline <= now)
        {
            _wake_event.wait(Duration.zero);    // no sleep, but still dispatch any ready I/O
            return;
        }
        _wake_event.wait(deadline - now);

        // count the system idle time to get a sense of load
        import urt.system : count_system_load;
        count_system_load(now);
    }

    static if (has_reactor_io)
    {
        // register a byte source with the main loop's I/O wait; delivery happens on the main
        // thread from inside wait_for_wake. the owner closes the file AFTER unwatch_io.
        bool watch_io(OsFile file, IoDataHandler on_data, IoErrorHandler on_error)
            => _wake_event.watch_io(file, on_data, on_error);

        void unwatch_io(OsFile file)
        {
            _wake_event.unwatch_io(file);
        }

        // the layer under watch_io: IoOp parking and watch_fd readiness
        ref Reactor reactor()
            => _wake_event;
    }

    void process_events()
    {
        import urt.atomic : atomicExchange, atomicFetchAdd, atomicLoad, MemoryOrder;
        import urt.log : writeWarning;

        enum Duration bulk_slice = msecs(500);
        enum SlowEventHandlerMs = 50;
        enum SlowEventFlushMs = 200;

        _wake_event.reset();
        MonoTime flush_start = getTime();
        Duration worst_event_dur;
        Duration worst_event_age;
        const(char)[] worst_event_queue = "none";
        size_t worst_event_func;
        size_t worst_event_ctx;
        uint priority_count, bulk_count, passes, slices;
        PendingEvent e;

        void timed(const(char)[] queue, MonoTime start, MonoTime when, size_t func, size_t ctx)
        {
            Duration d = getTime() - start;
            Duration age = start - when;
            if (d > worst_event_dur)
            {
                worst_event_dur = d;
                worst_event_age = age;
                worst_event_queue = queue;
                worst_event_func = func;
                worst_event_ctx = ctx;
            }
            if (d.as!"msecs" >= SlowEventHandlerMs)
                writeWarning("slow-", queue, "-event: ", d.as!"msecs", "ms age=", age.as!"msecs", "ms handler=", func, " ctx=", ctx);
        }

        void dispatch(const(char)[] queue)
        {
            MonoTime start = getTime();
            if (e.when == MonoTime.init)
                e.when = start;
            e.handler(e.when);
            timed(queue, start, e.when, cast(size_t)e.handler.funcptr, cast(size_t)e.handler.ptr);
        }

        void answer(DoorbellHandler handler, ubyte doorbell)
        {
            MonoTime start = getTime();
            handler(start);
            timed("doorbell", start, start, cast(size_t)handler, doorbell);
        }

        // taken once a flush: a handler that rings again is answered on the next loop, after the timers
        uint rung = g_doorbells.take();
        for (;;)
        {
            ++passes;
            g_doorbells.answer(rung & g_doorbells.control, &answer);
            bool any_priority = false;
            while (g_priority_events.dequeue(e))
            {
                atomicFetchAdd!(MemoryOrder.relaxed)(_priority_events_processed, 1);
                dispatch("priority");
                ++priority_count;
                any_priority = true;
            }

            g_doorbells.answer(rung & ~g_doorbells.control, &answer);
            rung = 0;
            MonoTime slice_end = getTime() + bulk_slice;
            bool any_bulk = false;
            while (g_bulk_events.dequeue(e))
            {
                atomicFetchAdd!(MemoryOrder.relaxed)(_bulk_events_processed, 1);
                dispatch("bulk");
                ++bulk_count;
                any_bulk = true;
                if (getTime() >= slice_end)
                {
                    ++slices;
                    log_event_flush(flush_start, worst_event_dur, worst_event_age, worst_event_queue, worst_event_func, worst_event_ctx, priority_count, bulk_count, passes, slices, true);
                    _wake_event.set();   // re-arm; let main loop fire timers,
                    return;              // then drop back in priority-first.
                }
            }

            if (!any_priority && !any_bulk)
                break;
        }
        if ((getTime() - flush_start).as!"msecs" >= SlowEventFlushMs)
            log_event_flush(flush_start, worst_event_dur, worst_event_age, worst_event_queue, worst_event_func, worst_event_ctx, priority_count, bulk_count, passes, slices, false);
    }

    void update()
    {
        import urt.log : writeWarning;

        enum SlowTickThresholdMs = 100;

        MonoTime tick_start = getTime();
        Duration worst_module_dur;
        const(char)[] worst_module_name;
        const(char)[] worst_module_phase;

        run_module_updates(ModulePhase.pre_update, "pre_update", worst_module_dur, worst_module_name, worst_module_phase);

        run_module_updates(ModulePhase.update, "update", worst_module_dur, worst_module_name, worst_module_phase);

        import urt.async : async_update;
        MonoTime async_t = getTime();
        async_update();
        Duration async_d = getTime() - async_t;
        if (async_d > worst_module_dur)
        {
            worst_module_dur = async_d;
            worst_module_name = "(async)";
            worst_module_phase = "async_update";
        }

        MonoTime devices_t = getTime();
        foreach (device; devices.values)
            device.update();
        Duration devices_d = getTime() - devices_t;
        if (devices_d > worst_module_dur)
        {
            worst_module_dur = devices_d;
            worst_module_name = "(devices)";
            worst_module_phase = "device.update";
        }

        MonoTime bindings_t = getTime();
        Collection!ProtocolBinding().update_all();
        Duration bindings_d = getTime() - bindings_t;
        if (bindings_d > worst_module_dur)
        {
            worst_module_dur = bindings_d;
            worst_module_name = "(bindings)";
            worst_module_phase = "binding.update";
        }

        run_module_updates(ModulePhase.post_update, "post_update", worst_module_dur, worst_module_name, worst_module_phase);

        Duration total = getTime() - tick_start;
        if (total.as!"msecs" >= SlowTickThresholdMs)
        {
            writeWarning("slow-tick: ", total.as!"msecs", "ms (worst: ", worst_module_name,
                         ".", worst_module_phase, " = ", worst_module_dur.as!"msecs", "ms)");
        }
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
            if (e.loading)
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
            _profiles.insert(basename.make_string(), ProfileCacheEntry(null, 0, true));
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

    import urt.meta.nullable;

    CommandState device_add(Session session, const(char)[] id, const(char)[] _profile, Nullable!(const(char)[]) name, Nullable!(const(char)[]) model)
    {
        DeviceAdd state = alloc!DeviceAdd(session, id, _profile, name ? name.value : null, model ? model.value : null);
        if (state.update() < CommandCompletionState.finished)
            return state;
        free(state);
        return null;
    }


    // /device/print command
    @TabComplete(&device_print_suggest)
    CommandState device_print(Session session, Nullable!(const(char)[]) filter, const(Variant)[] args)
    {
        const(char)[] pattern = filter ? filter.value : null;
        bool watch;
        bool expand_all;
        foreach (a; args)
        {
            auto s = a.asString();
            if (s == "-w" || s == "--watch")
                watch = true;
            else if (s == "-e" || s == "--expand")
                expand_all = true;
        }

        if (watch)
        {
            auto view = alloc!DeviceTreeView(session, this, pattern);
            view.default_expand = expand_all;
            return view;
        }

        return alloc!DevicePrint(session, this, pattern);
    }

    void element_set(Session session, const(char)[] element, Variant value)
    {
        Element* e = find_element(element);
        if (!e)
        {
            session.write_line("Element not found: ", element);
            return;
        }
        if (const(char)[] error = e.try_set(value))
            session.write_line("Cannot set ", element, ": ", error);
    }

    // element link API

    ElementLink* create_link(Element* a, const(char)[] a_path, Element* b, const(char)[] b_path, bool alias_link = false)
    {
        assert((a || a_path) && (b || b_path), "Must specify `a` and `b`");

        ElementLink* link = alloc!ElementLink();
        link.alias_link = alias_link;

        if (a)
            link.a.set_element(a);
        else
            link.a.set_path(a_path.make_string());

        if (b)
            link.b.set_element(b);
        else
            link.b.set_path(b_path.make_string());

        if (link.resolved)
            link.resolve();

        links ~= link;
        return link;
    }

    ComponentLink* create_component_link(const(char)[] a, const(char)[] b)
    {
        ComponentLink* link = alloc!ComponentLink();
        link.a_prefix = a.make_string();
        link.b_prefix = b.make_string();
        component_links ~= link;
        link.populate();
        return link;
    }

    void notify_element_created(Element* e)
    {
        signal_element_lifecycle(e, ElementLifecycleEvent.created);

        char[256] buf = void;
        ptrdiff_t len = e.full_path(buf);
        if (len <= 0 || len > buf.length)
            return;
        const(char)[] path = buf[0 .. len];

        foreach (link; links)
        {
            if (link.resolved)
                continue;
            if (link.a.dangling && link.a.path[] == path)
            {
                link.a.release();
                link.a.set_element(e);
            }
            if (link.b.dangling && link.b.path[] == path)
            {
                link.b.release();
                link.b.set_element(e);
            }
            if (link.resolved)
                link.resolve();
        }

        for (size_t i = 0; i < undecided_links.length; )
        {
            ref UndecidedLink u = undecided_links[i];
            if (path[] == u.a[] || path[] == u.b[])
                create_link(path[] == u.a[] ? e : null, u.a[], path[] == u.b[] ? e : null, u.b[]);
            else if (ComponentLink.under_prefix(path, u.a[]) || ComponentLink.under_prefix(path, u.b[]))
                create_component_link(u.a[], u.b[]);
            else
            {
                ++i;
                continue;
            }
            undecided_links.removeSwapLast(i);
        }

        // after the undecided pass so a link decided by this element also processes it
        for (size_t i = 0; i < component_links.length; )
        {
            ComponentLink* cl = component_links[i];
            if (cl.mismatched(path))
            {
                writeWarning("Cannot link component to element: '", path, "' is an element; dropping link '",
                             cl.a_prefix, "' <-> '", cl.b_prefix, "'");
                destroy_component_link(cl);
                continue;
            }
            cl.element_created(path, e);
            ++i;
        }

        // any device's pending refs may resolve to the new element via a leading-dot global path
        request_rebind();
    }

    // MAIN THREAD ONLY; coalesces creation bursts into one deferred rebind flush
    void request_rebind()
    {
        if (_rebind_scheduled)
            return;
        _rebind_scheduled = true;
        if (!post_event(&_flush_rebind, getTime(), EventPriority.bulk))
            _rebind_scheduled = false; // queue overflow; the next creation re-arms
    }

    private void _flush_rebind(MonoTime)
    {
        _rebind_scheduled = false;
        foreach (device; devices.values)
            device.try_bind_pending();
    }

    private bool _rebind_scheduled;

    void destroy_link(ElementLink* link)
    {
        link.unlink();
        links.removeFirstSwapLast(link);
        free(link);
    }

    void destroy_component_link(ComponentLink* link)
    {
        foreach (child; link.children.values)
            destroy_link(child);
        component_links.removeFirstSwapLast(link);
        free(link);
    }

    // /element/link commands

    void link_add(Session session, const(char)[] source, const(char)[] target)
    {
        Element* ae = resolve_global_element(source);
        Element* be = resolve_global_element(target);
        Component ac = ae ? null : resolve_global_component(source);
        Component bc = be ? null : resolve_global_component(target);

        if (ac && be)
        {
            session.write_line("Cannot link component '", source, "' to element '", target, "'");
            return;
        }
        if (ae && bc)
        {
            session.write_line("Cannot link element '", source, "' to component '", target, "'");
            return;
        }

        if (ac || bc)
            create_component_link(source, target);
        else if (ae || be)
            create_link(ae, source, be, target);
        else
            undecided_links ~= UndecidedLink(source.make_string(), target.make_string());
    }

    CommandState link_print(Session session)
    {
        import manager.console.table : print_table, Table;

        Table table;
        table.add_column("a");
        table.add_column("b");
        table.add_column("status");
        char[256] buf_a = void, buf_b = void;
        foreach (link; links)
        {
            const(char)[] a, b;
            if (link.a.dangling)
                a = link.a.path[];
            else
            {
                ptrdiff_t len = link.a.elem.full_path(buf_a);
                a = buf_a[0 .. len];
            }
            if (link.b.dangling)
                b = link.b.path[];
            else
            {
                ptrdiff_t len = link.b.elem.full_path(buf_b);
                b = buf_b[0 .. len];
            }
            table.add_row();
            table.cell(a);
            table.cell(b);
            table.cell(link.resolved ? "linked" : "pending");
        }

        foreach (cl; component_links)
        {
            size_t bound, pending;
            foreach (l; cl.children.values)
                l.resolved ? ++bound : ++pending;
            table.add_row();
            table.cell(cl.a_prefix[]);
            table.cell(cl.b_prefix[]);
            table.cell(tconcat("component: ", bound, " linked, ", pending, " pending"));
        }

        foreach (ref u; undecided_links)
        {
            table.add_row();
            table.cell(u.a[]);
            table.cell(u.b[]);
            table.cell("undecided");
        }
        if (table.num_rows == 0)
        {
            session.write_line("No element links");
            return null;
        }
        return print_table(session, table);
    }


private:

    static void run_module_updates(ModulePhase phase, const(char)[] phase_name, ref Duration worst_duration, ref const(char)[] worst_module, ref const(char)[] worst_phase)
    {
        foreach (ref entry; registrations)
        {
            auto hook = entry.hooks[phase];
            if (!hook)
                continue;

            MonoTime start = getTime();
            entry.invoke(hook);
            Duration elapsed = getTime() - start;
            if (elapsed > worst_duration)
            {
                worst_duration = elapsed;
                worst_module = entry.name;
                worst_phase = phase_name;
            }
        }
    }

    // runs in the freeing context, possibly an ISR
    static void note_pages_freed()
    {
        ring_from_isr(g_pages_freed);
    }

    static void pages_freed(MonoTime)
    {
        import urt.mem.pagepool : page_pool_wake;
        page_pool_wake();
    }

    bool enqueue_event(EventHandler handler, MonoTime when, EventPriority priority, bool report_overflow)
    {
        import urt.atomic : atomicFetchAdd, atomicFetchSub, MemoryOrder;
        import urt.log : writeError, writeWarning;

        bool ok;
        final switch (priority)
        {
            case EventPriority.control:
                atomicFetchAdd!(MemoryOrder.relaxed)(_priority_events_posted, 1);
                ok = g_priority_events.enqueue(PendingEvent(handler, when));
                if (!ok)
                {
                    atomicFetchSub!(MemoryOrder.relaxed)(_priority_events_posted, 1);
                    atomicFetchAdd!(MemoryOrder.relaxed)(_priority_event_overflows, 1);
                    if (report_overflow)
                        writeError("priority event queue overflow handler=", cast(size_t)handler.funcptr, " ctx=", cast(size_t)handler.ptr);
                }
                break;
            case EventPriority.bulk:
                atomicFetchAdd!(MemoryOrder.relaxed)(_bulk_events_posted, 1);
                ok = g_bulk_events.enqueue(PendingEvent(handler, when));
                if (!ok)
                {
                    atomicFetchSub!(MemoryOrder.relaxed)(_bulk_events_posted, 1);
                    atomicFetchAdd!(MemoryOrder.relaxed)(_bulk_event_overflows, 1);
                    if (report_overflow)
                        writeWarning("bulk event queue overflow handler=", cast(size_t)handler.funcptr, " ctx=", cast(size_t)handler.ptr);
                }
                break;
        }
        if (!ok)
            return false;
        _wake_event.set();
        return true;
}
    // Zero-ref profiles are retained: element descs and expressions
    // on surviving devices borrow the profile's string caches, so freeing needs
    // device-side ownership first. TODO: free when the last borrower dies.
    struct ProfileCacheEntry
    {
        Profile* profile;
        uint refs;
        bool loading;
    }

    Map!(String, ProfileCacheEntry) _profiles;
    String _profile_path = StringLit!"conf/profiles";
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
        if (!e)
            return;
        e.loading = false;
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

    Array!WallclockHandler _wallclock_handlers;

    struct ReactorTimer
    {
        ReactorTimer* next;
        ulong deadline;
        TimerHandler handler;
    }

    TimerQueue!ReactorTimer _timers;
    alias ReactorTimerPool = FreeList!(ReactorTimer, 1, false, MemFlags.none);
    ReactorTimerPool _timer_pool;

    // The single application may live in PSRAM. Its interrupt wake state must stay in internal RAM.
    version (Espressif)
        __gshared Reactor _wake_event;
    else
        Reactor _wake_event;

    shared uint _priority_events_posted;
    shared uint _bulk_events_posted;
    shared uint _priority_events_processed;
    shared uint _bulk_events_processed;
    shared uint _priority_event_overflows;
    shared uint _bulk_event_overflows;

    void log_event_flush(MonoTime flush_start, Duration worst_event_dur, Duration worst_event_age,
                         const(char)[] worst_event_queue, size_t worst_event_func,
                         size_t worst_event_ctx, uint priority_count, uint bulk_count,
                         uint passes, uint slices, bool sliced)
    {
        import urt.atomic : atomicLoad, MemoryOrder;
        import urt.log : writeWarning;

        uint priority_posted = atomicLoad!(MemoryOrder.relaxed)(_priority_events_posted);
        uint bulk_posted = atomicLoad!(MemoryOrder.relaxed)(_bulk_events_posted);
        uint priority_processed = atomicLoad!(MemoryOrder.relaxed)(_priority_events_processed);
        uint bulk_processed = atomicLoad!(MemoryOrder.relaxed)(_bulk_events_processed);
        Duration total = getTime() - flush_start;
        writeWarning("event-flush: ", total.as!"msecs", "ms priority=", priority_count,
                     " bulk=", bulk_count, " passes=", passes, " slices=", slices,
                     sliced ? " sliced" : " drained",
                     " queued(priority=", priority_posted - priority_processed,
                     " bulk=", bulk_posted - bulk_processed, ")",
                     " overflows(priority=", atomicLoad!(MemoryOrder.relaxed)(_priority_event_overflows),
                     " bulk=", atomicLoad!(MemoryOrder.relaxed)(_bulk_event_overflows), ")",
                     " worst=", worst_event_queue, ":", worst_event_dur.as!"msecs",
                     "ms age=", worst_event_age.as!"msecs", "ms handler=", worst_event_func,
                     " ctx=", worst_event_ctx);
    }

    // legacy 20Hz update poll; slated for removal once its remaining supports migrate off it
    void tick(MonoTime scheduled)
    {
        update();

        MonoTime next = scheduled + msecs(1000 / update_rate_hz);
        MonoTime now = getTime();
        if (next <= now)
            next = now + msecs(1000 / update_rate_hz);
        schedule(next, &tick);
    }

    void heartbeat(MonoTime scheduled)
    {
        MonoTime now = getTime();
        foreach (handler; _heartbeat_handlers)
            handler(now);

        immutable next = next_periodic_deadline(scheduled.ticks, 1.seconds.ticks, getTime().ticks);
        schedule(MonoTime(next), &heartbeat);
    }

    Array!HeartbeatHandler _heartbeat_handlers;
}

Element* resolve_element(EID eid) nothrow @nogc
{
    if (eid.container.type_index == CollectionType.device)
        return g_app.devices.resolve(eid);
    if (BaseObject o = get_item(eid.container))
        return o.find_prop_element(eid.index);
    return null;
}

Element* resolve_global_element(const(char)[] path) nothrow @nogc
{
    const(char)[] rest = path;
    const(char)[] device_id = rest.split!'.';
    if (rest.empty)
        return null;
    if (Device* d = device_id in g_app.devices)
        return (*d).find_element(rest);
    return null;
}

Component resolve_global_component(const(char)[] path) nothrow @nogc
{
    const(char)[] rest = path;
    const(char)[] device_id = rest.split!'.';
    if (device_id.empty)
        return null;
    if (Device* d = device_id in g_app.devices)
    {
        if (rest.empty)
            return *d;
        return (*d).find_component(rest);
    }
    return null;
}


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
        import manager.profile : ElementDesc;
        import manager.device : create_device_from_profile;

        if (_cancelled)
            return CommandCompletionState.cancelled;

        // acquired for the device's lifetime; never released
        Profile* profile;
        CompletionStatus status = g_app.acquire_profile(_profile[], profile);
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


private Variant device_display_value(const(Element)* e)
{
    if (!e.format.valid || !e.has_value)
        return Variant();
    const(DataFormat)* fmt = e.data_format;
    if (fmt.type != ValueType.f32 || !fmt.is_scalar)
        return e.value;

    // Keep double precision when the formatter may rescale the reading.
    if (fmt.desc == DataFormat.Desc.quantity && (!fmt.unit.siScale || fmt.unit.exp != 0))
        return e.value;
    Variant value = Variant(e.read!float());
    if (fmt.desc == DataFormat.Desc.quantity)
        value.set_unit(fmt.unit);
    return value;
}

static if (has!"automation" || has!"mqtt") unittest
{
    // A second application startup fails on Windows, regardless of test order.
    auto app = create_application();
    scope(exit) shutdown_application();
    version (automation) test_timer_release(app);
    test_lost_transport();
    version (mqtt)
    {
        import protocol.mqtt.ha_discovery : test_ha_discovery;
        test_ha_discovery(app);
    }
    version (UseInternalIPStack) version (inet6)
    {
        import protocol.ip : test_udp6_links;
        test_udp6_links();
    }
}

version (unittest) version (automation)
private void test_timer_release(Application app)
{
    import apps.automation : Automation;
    import manager.base : ObjectFlags;
    import manager.expression : NamedArgument, make_script;

    // Advance only these rules' deadlines, leaving the application tick and heartbeat alone.
    auto pending = app._timers;
    app._timers = typeof(app._timers).init;
    scope(exit) app._timers = pending;
    auto rules = Collection!Automation();
    auto remove = rules.create("drop", ObjectFlags.none, NamedArgument("schedule", 1.seconds),
        NamedArgument("do", make_script("/automation/remove drop")));
    auto change = rules.create("change", ObjectFlags.none, NamedArgument("schedule", 1.seconds),
        NamedArgument("do", make_script("/automation/set change schedule=3s")));
    assert(remove && change);
    assert(app._timers.front && app._timers.front.next && !app._timers.front.next.next);
    auto first = MonoTime(app._timers.front.next.deadline);
    app.process_due(first.ticks);
    assert(remove.run_count == 1);
    assert(!rules.get("drop"));
    assert(change.run_count == 1 && !app._timers.front);

    // Shutdown runs in the sink. The next update starts the replacement.
    auto earliest = getTime() + 3.seconds;
    rules.update_all();
    auto next = app.process_due((first + 1.seconds).ticks);
    assert(change.run_count == 1 && next >= earliest && next <= getTime() + 3.seconds);
    foreach (count; 2 .. 4)
    {
        assert(app._timers.front && !app._timers.front.next);
        auto following = app.process_due(next.ticks);
        assert(change.run_count == count && following == next + 3.seconds);
        next = following;
    }
    change.destroy();
    rules.update_all();
    assert(!app._timers.front);

    auto listeners = app._wallclock_handlers.length;
    auto daily = rules.create("daily", ObjectFlags.none, NamedArgument("on", "at:12:00"),
        NamedArgument("do", make_script("/automation/remove daily")));
    assert(daily && app._wallclock_handlers.length == listeners + 1);
    app.process_due(app._timers.deadline());
    assert(daily.run_count == 1 && !rules.get("daily"));
    assert(!app._timers.front && app._wallclock_handlers.length == listeners);
    rules.update_all();
}

unittest
{
    static const(char)[] display(ref Element e, char[] buf)
    {
        Table table;
        table.add_column("value");
        table.add_row();
        table.cell(device_display_value(&e));
        size_t[1] widths = [32];
        auto len = table.format_row(buf, widths[], 0);
        enum clear_line = "\x1b[K";
        assert(len >= clear_line.length && buf[len - clear_line.length .. len] == clear_line);
        return buf[0 .. len - clear_line.length];
    }

    static void check_display(T)(T sample, const(char)[] expected)
    {
        Element e;
        e.format = register_value_format!T();
        e.write_sample(sample);
        char[40] buf;
        assert(display(e, buf) == expected);
    }

    check_display(3.2616f, "3.2616");
    check_display(Quantity!(float, ScaledUnit(Volt))(3.2616f), "3.2616V");
    check_display(Quantity!(double, ScaledUnit(Volt))(3.2616000123), "3.2616000123V");
    check_display(Quantity!(ubyte, Percent)(100), "100%");
    check_display(Quantity!(uint, ScaledUnit(Metre, -9))(1310), "1310nm");

    alias Decivolts = Quantity!(float, ScaledUnit(Volt, -1));
    Element e;
    char[40] buf;
    assert(display(e, buf).length == 0);
    e.format = register_value_format!Decivolts();
    assert(display(e, buf).length == 0);
    foreach (reading; [1.250000238418579f, 1.2500003576278687f])
    {
        e.write_sample(Decivolts(reading));
        auto printed = display(e, buf);
        assert(printed.length && printed[$ - 1] == 'V');
        Decivolts parsed;
        assert(parsed.fromString(printed) == printed.length && parsed.value == reading);
    }
    e.invalidate();
    assert(display(e, buf).length == 0);
}


final class DevicePrint : TablePrint
{
nothrow @nogc:

    ~this() {}

    this(Session session, Application app, const(char)[] pattern)
    {
        super(session);
        _app = app;
        _pattern = pattern.make_string();
        table.add_column("name");
        table.add_column("value");
        table.add_column("age", Table.TextAlign.right);
        start();
    }

protected:
    override void walk()
    {
        import urt.mem.temp : tconcat;

        enum t_branch = "├─ ";
        enum t_last   = "└─ ";
        enum t_pipe   = "│  ";
        enum t_blank  = "   ";

        SysTime now = getSysTime();

        Array!char path;
        Array!char prefix;

        bool path_matches()
            => _pattern.length == 0 || wildcard_match(_pattern[], path[]);

        void push(const(char)[] id)
        {
            path ~= '.';
            path ~= id;
        }

        bool subtree_matches(Component c)
        {
            if (path_matches())
                return true;
            size_t reset = path.length;
            scope(exit) path.resize(reset);
            foreach (e; c.elements)
            {
                push(e.id[]);
                if (path_matches())
                    return true;
                path.resize(reset);
            }
            foreach (sc; c.components)
            {
                push(sc.id[]);
                if (subtree_matches(sc))
                    return true;
                path.resize(reset);
            }
            return false;
        }

        bool emit_node(Component c, bool is_last, bool is_root, ubyte depth)
        {
            const(char)[] branch = is_root ? "" : (is_last ? t_last : t_branch);
            const(char)[] label = c.name.length ? tconcat(c.id[], " (", c.name[], ")") : c.id[];
            if (!row(tconcat(prefix[], branch, label), c.template_.length ? tconcat("[", c.template_[], "]") : "", ""))
                return false;

            size_t path_reset = path.length;
            size_t prefix_reset = prefix.length;
            scope(exit) { path.resize(path_reset); prefix.resize(prefix_reset); }

            if (!is_root)
                prefix ~= (is_last ? t_blank : t_pipe);

            size_t visible;
            foreach (e; c.elements)
            {
                push(e.id[]);
                if (path_matches())
                    ++visible;
                path.resize(path_reset);
            }
            foreach (sc; c.components)
            {
                push(sc.id[]);
                if (subtree_matches(sc))
                    ++visible;
                path.resize(path_reset);
            }

            size_t emitted;
            foreach (e; c.elements)
            {
                push(e.id[]);
                scope(exit) path.resize(path_reset);
                if (!path_matches())
                    continue;
                ++emitted;
                bool last = emitted == visible;
                if (!row(tconcat(prefix[], last ? t_last : t_branch, e.id[]), device_display_value(e), e.last_update && e.sampling_mode != SamplingMode.constant ? tformat("{0,t2.1}", now - e.last_update) : ""))
                    return false;
                end(depth);
            }
            foreach (sc; c.components)
            {
                push(sc.id[]);
                scope(exit) path.resize(path_reset);
                if (!subtree_matches(sc))
                    continue;
                ++emitted;
                bool last = emitted == visible;
                if (!emit_node(sc, last, false, cast(ubyte)(depth + 1)))
                    return false;
                end(depth);
            }
            return true;
        }

        foreach (slot; resume_key .. _app.devices.slot_count + 1)
        {
            Device dev = _app.devices.at(slot);
            if (!dev)
                continue;
            path.clear();
            prefix.clear();
            path ~= dev.id[];
            if (!subtree_matches(dev))
                continue;
            begin_block(slot);
            if (!emit_node(dev, true, true, 1))
                return;
            end(0);
        }
    }

private:
    Application _app;
    String _pattern;
}


final class DeviceTreeView : TreeViewState
{
nothrow @nogc:

    ~this() {}

    this(Session session, Application app, const(char)[] pattern)
    {
        super(session, null);
        _app = app;
        if (pattern.length > 0)
        {
            _pattern = pattern.make_string();
            compute_auto_expand();
        }
    }

    override void configure_columns(ref Table table)
    {
        table.add_column("value");
        table.add_column("age", Table.TextAlign.right);
    }

    override bool default_expanded(const(char)[] id)
    {
        if (super.default_expanded(id))
            return true;
        if (_pattern.length == 0)
            return false;
        uint start = 0;
        foreach (end; _auto_expand_ends[])
        {
            if (_auto_expand_paths[start .. end] == id)
                return true;
            start = end;
        }
        return false;
    }

    override void walk_tree(scope TreeYield yield)
    {
        import urt.mem.temp : tconcat;

        SysTime now = getSysTime();
        Array!char path;

        void emit_element(Element* e, uint depth, bool is_last)
        {
            TreeNodeInfo info = TreeNodeInfo(path[], e.id[], depth, is_last, false);
            yield(info, (ref Table t) {
                t.cell(device_display_value(e));
                t.cell(e.last_update && e.sampling_mode != SamplingMode.constant
                    ? tformat("{0,t2.1}", now - e.last_update) : "");
            });
        }

        void emit_component(Component c, uint depth, bool is_last)
        {
            const(char)[] label = c.name.length ? tconcat(c.id[], " (", c.name[], ")") : c.id[];
            size_t total = c.elements.length + c.components.length;
            TreeNodeInfo info = TreeNodeInfo(path[], label, depth, is_last, total > 0);
            bool descend = yield(info, (ref Table t) {
                t.cell(c.template_.length ? tconcat("[", c.template_[], "]") : "");
                t.cell("");
            });

            if (!descend || total == 0)
                return;

            size_t emitted;
            size_t reset = path.length;
            foreach (e; c.elements)
            {
                ++emitted;
                path ~= '.';
                path ~= e.id[];
                emit_element(e, depth + 1, emitted == total);
                path.resize(reset);
            }
            foreach (sc; c.components)
            {
                ++emitted;
                path ~= '.';
                path ~= sc.id[];
                emit_component(sc, depth + 1, emitted == total);
                path.resize(reset);
            }
        }

        size_t total_devs = _app.devices.length;
        size_t emitted_devs;
        foreach (dev; _app.devices.values)
        {
            ++emitted_devs;
            path.clear();
            path ~= dev.id[];
            emit_component(dev, 0, emitted_devs == total_devs);
        }
    }

private:
    Application _app;
    String _pattern;
    Array!char _auto_expand_paths;
    Array!uint _auto_expand_ends;

    void compute_auto_expand()
    {
        Array!char path;

        void add_with_ancestors(const(char)[] p)
        {
            size_t end = p.length;
            while (end > 0)
            {
                const(char)[] sub = p[0 .. end];
                bool present;
                uint start = 0;
                foreach (e; _auto_expand_ends[])
                {
                    if (_auto_expand_paths[start .. e] == sub)
                    {
                        present = true;
                        break;
                    }
                    start = e;
                }
                if (!present)
                {
                    _auto_expand_paths ~= sub;
                    _auto_expand_ends ~= cast(uint)_auto_expand_paths.length;
                }
                size_t prev_dot = end;
                foreach_reverse (i, c; sub)
                {
                    if (c == '.')
                    {
                        prev_dot = i;
                        break;
                    }
                }
                if (prev_dot == end)
                    break;
                end = prev_dot;
            }
        }

        void check(const(char)[] p)
        {
            if (wildcard_match(_pattern[], p))
                add_with_ancestors(p);
        }

        void walk_paths(Component c)
        {
            check(path[]);
            foreach (e; c.elements)
            {
                size_t r = path.length;
                path ~= '.';
                path ~= e.id[];
                check(path[]);
                path.resize(r);
            }
            foreach (sc; c.components)
            {
                size_t r = path.length;
                path ~= '.';
                path ~= sc.id[];
                walk_paths(sc);
                path.resize(r);
            }
        }

        foreach (dev; _app.devices.values)
        {
            path.clear();
            path ~= dev.id[];
            walk_paths(dev);
        }
    }
}


Array!String device_print_suggest(bool is_value, const(char)[] name, const(char)[] value) nothrow @nogc
{
    Array!String result;

    if (!is_value)
    {
        static immutable flags = ["-e", "-w", "--expand", "--watch"];
        foreach (f; flags)
        {
            if (f.startsWith(name))
                result ~= f.make_string();
        }
        return result;
    }

    if (name != "filter" || g_app is null)
        return result;

    size_t last_dot = value.findLast('.');
    const(char)[] parent_path = last_dot == value.length ? null : value[0 .. last_dot];
    const(char)[] partial = last_dot == value.length ? value : value[last_dot + 1 .. $];

    Array!char buf;
    if (parent_path.length > 0)
    {
        buf ~= parent_path;
        buf ~= '.';
    }
    size_t reset = buf.length;

    void emit(const(char)[] id)
    {
        if (!id.startsWith(partial))
            return;
        buf.resize(reset);
        buf ~= id;
        result ~= buf[].make_string();
    }

    if (parent_path.length == 0)
    {
        foreach (dev; g_app.devices.values)
            emit(dev.id[]);
        return result;
    }

    Component parent = g_app.find_component(parent_path);
    if (parent is null)
        return result;
    foreach (e; parent.elements)
        emit(e.id[]);
    foreach (sc; parent.components)
        emit(sc.id[]);
    return result;
}


private:

struct PendingEvent
{
    EventHandler handler;
    MonoTime     when;
}

__gshared MpscQueue!(PendingEvent, 32)  g_priority_events;
__gshared MpscQueue!(PendingEvent, 256) g_bulk_events;

struct Doorbells
{
nothrow @nogc:
    ubyte register(DoorbellHandler handler, EventPriority priority)
    {
        assert(_count < _handlers.length, "out of doorbells");
        immutable ubyte doorbell = _count++;
        _handlers[doorbell] = handler;
        if (priority == EventPriority.control)
            _control |= 1u << doorbell;
        return doorbell;
    }

    // true when this ring set the bit, so a run of rings wakes the loop once; a ring that finds it set still swaps,
    // which publishes the ringer's writes to the flush that takes the bit
    @critical bool ring(ubyte doorbell)
    {
        import urt.atomic : atomicLoad, cas, MemoryOrder;
        immutable uint bit = 1u << doorbell;
        uint seen;
        do
            seen = atomicLoad!(MemoryOrder.relaxed)(_rung);
        while (!cas(&_rung, seen, seen | bit));
        return (seen & bit) == 0;
    }

    uint take()
    {
        import urt.atomic : atomicExchange, atomicLoad, MemoryOrder;
        return atomicLoad!(MemoryOrder.relaxed)(_rung) ? atomicExchange(&_rung, 0u) : 0;
    }

    uint control() const pure
        => _control;

    void answer(uint rung, scope void delegate(DoorbellHandler handler, ubyte doorbell) nothrow @nogc run) const
    {
        import urt.util : ctz;
        while (rung)
        {
            immutable ubyte doorbell = cast(ubyte)ctz!true(rung);
            rung &= rung - 1;
            run(_handlers[doorbell], doorbell);
        }
    }

private:
    DoorbellHandler[32] _handlers;
    shared uint _rung;
    uint _control;
    ubyte _count;
}

__gshared Doorbells g_doorbells;
__gshared ubyte g_pages_freed;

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
            if (g_app)
                g_app.finish_profile_load(this);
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

enum Boolean : ubyte
{
    true_ = 0,
    false_ = 1
}

Variant select(Variant[] args)
{
    if (args.length != 3)
        return Variant();
    bool b;
    if (args[0].isBool)
        b = args[0].asBool;
    else if (args[0].isNumber && !args[0].isQuantity)
        b = args[0].asDouble() != 0;
    else if (args[0].isString())
    {
        const(char)[] str = args[0].asString();
        switch (str)
        {
            case "true":
            case "yes":
                b = true;
                break;
            case "false":
            case "no":
                b = false;
                break;
            default:
                import urt.conv : parse_float;
                size_t taken;
                double f = str.parse_float(&taken);
                if (taken != str.length)
                    return Variant();
                b = f ? true : false;
                break;
        }
    }
    else
        return Variant();
    return b ? args[1] : args[2];
}

Variant to_int(Variant[] args)
{
    if (args.length < 1 || args.length > 2)
        return Variant();
    if (args[0].isBool)
        return Variant(cast(ubyte)args[0].asBool);
    if (args[0].isNumber)
    {
        // quantities yield their value in their own scale; the unit is the caller's context
        if (args[0].isQuantity)
            return Variant(cast(long)args[0].asQuantity!double().value);
        return Variant(cast(long)args[0].asDouble);
    }
    if (args[0].isString)
    {
        const(char)[] text = args[0].asString.trim();
        size_t taken;
        double value = text.parse_float(&taken);
        if (!text.empty && taken == text.length)
            return Variant(cast(long)value);
    }
    return args.length == 2 ? args[1] : Variant();
}

Variant to_float(Variant[] args)
{
    if (args.length < 1 || args.length > 2)
        return Variant();
    if (args[0].isBool)
        return Variant(args[0].asBool ? 1.0 : 0.0);
    if (args[0].isNumber)
    {
        if (args[0].isQuantity)
            return Variant(args[0].asQuantity!double().value);
        if (args[0].isDouble)
            return args[0];
        return Variant(args[0].asDouble);
    }
    if (args[0].isString)
    {
        const(char)[] text = args[0].asString.trim();
        size_t taken;
        double value = text.parse_float(&taken);
        if (!text.empty && taken == text.length)
            return Variant(value);
    }
    return args.length == 2 ? args[1] : Variant();
}

Variant to_bool(Variant[] args)
{
    if (args.length < 1 || args.length > 2)
        return Variant();
    if (args[0].isBool)
        return args[0];
    if (args[0].isNumber && !args[0].isQuantity)
    {
        double value = args[0].asDouble;
        if (value == 0 || value == 1)
            return Variant(value != 0);
    }
    else if (args[0].isString)
    {
        import urt.string.ascii : cmp;
        const(char)[] text = args[0].asString.trim();
        if (!cmp!true(text, "true") || !cmp!true(text, "yes") ||
            !cmp!true(text, "on") || !cmp!true(text, "enable") || text == "1")
            return Variant(true);
        if (!cmp!true(text, "false") || !cmp!true(text, "no") ||
            !cmp!true(text, "off") || !cmp!true(text, "disable") || text == "0")
            return Variant(false);
    }
    return args.length == 2 ? args[1] : Variant();
}

Variant to_string(Variant[] args)
{
    if (args.length != 1)
        return Variant();
    if (args[0].isString)
        return args[0];
    MutableString!0 text;
    text.format("{0}", args[0]);
    return Variant(String(text.move));
}

Variant is_number(Variant[] args)
{
    if (args.length != 1)
        return Variant(false);
    if (args[0].isNumber)
    {
        double value = args[0].asDouble;
        return Variant(value == value && value != double.infinity && value != -double.infinity);
    }
    if (!args[0].isString)
        return Variant(false);
    const(char)[] text = args[0].asString.trim();
    size_t taken;
    double value = text.parse_float(&taken);
    return Variant(!text.empty && taken == text.length && value == value && value != double.infinity && value != -double.infinity);
}

Variant intrinsic_abs(Variant[] args)
{
    if (args.length != 1 || !args[0].isNumber || args[0].is_enum)
        return Variant();
    import urt.math : fabs;
    if (args[0].isUlong)
        return args[0];
    if (args[0].isLong)
    {
        const q = args[0].asQuantity!long;
        ulong value = ulong(-q.value); // handle the case of long.min
        return Variant(Quantity!ulong(value, q.unit));
    }
    VarQuantity value = args[0].asQuantity;
    value.value = fabs(value.value);
    return Variant(value);
}

Variant intrinsic_round(Variant[] args)
{
    if (args.length < 1 || args.length > 4 ||
        (args.length >= 2 && !args[1].isLong))
        return Variant();

    double value;
    if (args[0].isNumber)
        value = args[0].asDouble;
    else if (args[0].isString)
    {
        const(char)[] text = args[0].asString.trim();
        size_t taken;
        value = text.parse_float(&taken);
        if (text.empty || taken != text.length)
            return args.length == 4 ? args[3] : Variant();
    }
    else
        return args.length == 4 ? args[3] : Variant();

    int precision = args.length >= 2 ? args[1].asInt : 0;
    if (precision < -15 || precision > 15)
        return Variant();
    double scale = 1;
    foreach (_; 0 .. (precision < 0 ? -precision : precision))
        scale *= 10;
    double scaled = precision < 0 ? value / scale : value * scale;

    const(char)[] method = "common";
    if (args.length >= 3)
    {
        if (!args[2].isString)
            return Variant();
        method = args[2].asString;
    }
    if (method == "half")
        scaled *= 2;

    long truncated = cast(long)scaled;
    if (method == "common" || method == "half")
    {
        import urt.math : fabs;
        double remainder = fabs(scaled - truncated);
        if (remainder > 0.5 || (remainder == 0.5 && (truncated & 1)))
            truncated += scaled < 0 ? -1 : 1;
    }
    else if (method == "floor")
    {
        if (scaled < truncated)
            --truncated;
    }
    else if (method == "ceil")
    {
        if (scaled > truncated)
            ++truncated;
    }
    else
        return Variant();

    double result = precision < 0 ? truncated * scale : truncated / scale;
    if (method == "half")
        result /= 2;
    return Variant(result);
}

Variant intrinsic_min(Variant[] args)
    => numeric_extreme(args, false);

Variant intrinsic_max(Variant[] args)
    => numeric_extreme(args, true);

Variant numeric_extreme(Variant[] args, bool greatest)
{
    Variant[] values = args;
    if (args.length == 1 && args[0].isArray)
        values = args[0].asArray[];
    if (values.empty || !values[0].isNumber || values[0].is_enum)
        return Variant();
    size_t best;
    VarQuantity extreme = values[0].asQuantity;
    foreach (i; 1 .. values.length)
    {
        if (!values[i].isNumber || values[i].is_enum)
            return Variant();
        VarQuantity value = values[i].asQuantity;
        if (!value.isCompatible(extreme))
            return Variant();
        if ((greatest && value > extreme) || (!greatest && value < extreme))
        {
            best = i;
            extreme = value;
        }
    }
    return values[best];
}

Variant intrinsic_is_null(Variant[] args)
{
    return Variant(args.length == 1 && args[0].isNull);
}

Variant intrinsic_truthy(Variant[] args)
{
    if (args.length != 1)
        return Variant(false);
    ref Variant value = args[0];
    if (value.isBool)
        return Variant(value.asBool);
    if (value.isNumber)
        return Variant(value.asDouble != 0);
    if (value.isString || value.isArray || value.isObject || value.isBuffer)
        return Variant(value.length != 0);
    return Variant(false);
}

Variant intrinsic_lower(Variant[] args)
{
    if (args.length != 1 || !args[0].isString)
        return Variant();
    import urt.string.ascii : to_lower;
    MutableString!0 result = MutableString!0(args[0].asString);
    result[].to_lower;
    return Variant(String(result.move));
}

Variant intrinsic_upper(Variant[] args)
{
    if (args.length != 1 || !args[0].isString)
        return Variant();
    import urt.string.ascii : to_upper;
    MutableString!0 result = MutableString!0(args[0].asString);
    result[].to_upper;
    return Variant(String(result.move));
}

Variant intrinsic_trim(Variant[] args)
{
    if (args.length != 1 || !args[0].isString)
        return Variant();
    return Variant(args[0].asString.trim());
}

Variant intrinsic_length(Variant[] args)
{
    if (args.length != 1 ||
        !(args[0].isString || args[0].isArray || args[0].isObject || args[0].isBuffer))
        return Variant();
    return Variant(args[0].length);
}

Variant intrin_shim_1(alias fn)(Variant[] args)
    => call_unary_math(args, &fn);

Variant intrin_shim_2(alias fn)(Variant[] args)
    => call_binary_math(args, &fn);

Variant apparent(Variant[] args)
    => reactive_shift(args, true);

Variant reactive(Variant[] args)
    => reactive_shift(args, false);

Variant reactive_shift(Variant[] args, bool add)
{
    import urt.math : sqrt;
    if (args.length != 2 || !args[0].isNumber || !args[1].isNumber)
        return Variant();
    VarQuantity a = args[0].asQuantity();
    VarQuantity b = args[1].asQuantity();
    Unit unit = a.unit.unit;
    if (!a.isCompatible(b) || (unit.pack != 0 && unit != Watt))
        return Variant();
    double an = a.normalise().value, bn = b.normalise().value;
    an *= an; bn *= bn;
    double r = sqrt(add ? an + bn : an - bn);
    return Variant(VarQuantity(r, ScaledUnit(unit)));
}


private:

extern(C) alias UnaryMath = double function(double) nothrow @nogc;
extern(C) alias BinaryMath = double function(double, double) nothrow @nogc;

Variant call_unary_math(Variant[] args, UnaryMath fn)
{
    if (args.length != 1 || !args[0].isNumber)
        return Variant();
    return Variant(fn(args[0].asDouble()));
}

Variant call_binary_math(Variant[] args, BinaryMath fn)
{
    if (args.length != 2 || !args[0].isNumber || !args[1].isNumber)
        return Variant();
    return Variant(fn(args[0].asDouble(), args[1].asDouble()));
}

extern(C) double intrinsic_math_pow(double base, double exponent)
{
    import urt.math : pow;
    return pow(base, exponent);
}

struct IntrinsicRegistration
{
    String name;
    IntrinsicFunction call;
}

immutable IntrinsicRegistration[] builtin_intrinsics = () {
    import urt.math : sqrt, sin, cos, tan, asin, acos, atan, atan2;

    return [
        IntrinsicRegistration(StringLit!"select", &select),
        IntrinsicRegistration(StringLit!"to_int", &to_int),
        IntrinsicRegistration(StringLit!"to_float", &to_float),
        IntrinsicRegistration(StringLit!"to_bool", &to_bool),
        IntrinsicRegistration(StringLit!"to_string", &to_string),
        IntrinsicRegistration(StringLit!"is_number", &is_number),
        IntrinsicRegistration(StringLit!"abs", &intrinsic_abs),
        IntrinsicRegistration(StringLit!"round", &intrinsic_round),
        IntrinsicRegistration(StringLit!"min", &intrinsic_min),
        IntrinsicRegistration(StringLit!"max", &intrinsic_max),
        IntrinsicRegistration(StringLit!"is_null", &intrinsic_is_null),
        IntrinsicRegistration(StringLit!"truthy", &intrinsic_truthy),
        IntrinsicRegistration(StringLit!"lower", &intrinsic_lower),
        IntrinsicRegistration(StringLit!"upper", &intrinsic_upper),
        IntrinsicRegistration(StringLit!"trim", &intrinsic_trim),
        IntrinsicRegistration(StringLit!"length", &intrinsic_length),
        IntrinsicRegistration(StringLit!"math.pow", &intrin_shim_2!intrinsic_math_pow),
        IntrinsicRegistration(StringLit!"math.sqrt", &intrin_shim_1!sqrt),
        IntrinsicRegistration(StringLit!"math.sin", &intrin_shim_1!sin),
        IntrinsicRegistration(StringLit!"math.cos", &intrin_shim_1!cos),
        IntrinsicRegistration(StringLit!"math.tan", &intrin_shim_1!tan),
        IntrinsicRegistration(StringLit!"math.asin", &intrin_shim_1!asin),
        IntrinsicRegistration(StringLit!"math.acos", &intrin_shim_1!acos),
        IntrinsicRegistration(StringLit!"math.atan", &intrin_shim_1!atan),
        IntrinsicRegistration(StringLit!"math.atan2", &intrin_shim_2!atan2),
        IntrinsicRegistration(StringLit!"energy.apparent", &apparent),
        IntrinsicRegistration(StringLit!"energy.reactive", &reactive),
    ];
}();


unittest
{
    import urt.math : sqrt;

    Variant[2] operands = [Variant(2), Variant(3)];
    assert(intrin_shim_2!intrinsic_math_pow(operands[]).asDouble() == 8);
    assert(intrin_shim_2!intrinsic_math_pow(operands[0 .. 1]).isNull);
    operands[0] = Variant(9);
    assert(intrin_shim_1!sqrt(operands[0 .. 1]).asDouble() == 3);
    operands[0] = Variant();
    assert(intrin_shim_1!sqrt(operands[0 .. 1]).isNull);

    static struct Log
    {
        static __gshared char[16] seen;
        static __gshared uint length;
        static __gshared Doorbells* bells;
        static __gshared ubyte again;
        static __gshared bool keep_ringing;
    nothrow @nogc:
        static void control(MonoTime) { seen[length++] = 'c'; }
        static void bulk(MonoTime) { seen[length++] = 'b'; }
        static void rerun(MonoTime)
        {
            seen[length++] = 'r';
            if (keep_ringing)
                bells.ring(again);
        }
        void run(DoorbellHandler handler, ubyte)
        {
            handler(MonoTime());
        }
    }
    Doorbells bells;
    Log log;
    Log.bells = &bells;
    void flush()
    {
        immutable uint rung = bells.take();
        bells.answer(rung & bells.control, &log.run);
        bells.answer(rung & ~bells.control, &log.run);
    }
    const(char)[] seen()
        => Log.seen[0 .. Log.length];

    immutable ubyte bulk = bells.register(&Log.bulk, EventPriority.bulk);
    immutable ubyte control = bells.register(&Log.control, EventPriority.control);
    Log.again = bells.register(&Log.rerun, EventPriority.bulk);
    assert(bells.control == 1u << control);

    // rings coalesce until a flush takes them; control doorbells answer in the control phase whatever their order
    assert(bells.ring(bulk) && !bells.ring(bulk) && bells.ring(control));
    flush();
    assert(seen == "cb" && !bells.take());

    // a handler that rings again is answered by the next flush, not this one
    Log.length = 0;
    Log.keep_ringing = true;
    bells.ring(Log.again);
    flush();
    assert(seen == "r");
    Log.keep_ringing = false;
    flush();
    assert(seen == "rr" && !bells.take());
}

version (BareMetal) {} else
unittest
{
    import urt.atomic : atomicLoad, atomicStore, MemoryOrder;
    import urt.thread : thread_join, thread_spawn;

    // a ring that finds its bit already set still publishes what the ringer wrote before it
    enum ubyte doorbell = 0;
    enum uint rounds = 200_000;
    static struct Flush
    {
        static __gshared Doorbells bells;
        static shared uint work, observed, begin, done;
    nothrow @nogc:
        void run()
        {
            foreach (i; 1 .. rounds + 1)
            {
                while (atomicLoad(begin) != i)
                {}
                bells.take();
                atomicStore!(MemoryOrder.relaxed)(observed, atomicLoad!(MemoryOrder.acquire)(work));
                atomicStore(done, i);
            }
        }
    }
    Flush flush;
    void* consumer = thread_spawn(&flush.run);
    assert(consumer);
    uint lost;
    foreach (i; 1 .. rounds + 1)
    {
        Flush.bells.ring(doorbell);
        atomicStore(Flush.work, 0u);
        atomicStore(Flush.begin, i);
        atomicStore!(MemoryOrder.release)(Flush.work, 1u);
        immutable bool fresh = Flush.bells.ring(doorbell);
        while (atomicLoad(Flush.done) != i)
        {}
        lost += !fresh && atomicLoad(Flush.observed) == 0;
    }
    thread_join(consumer);
    assert(lost == 0, "a coalesced ring lost the work before it");
}

version (unittest)
private void test_lost_transport()
{
    import manager.base : ObjectFlags;
    import manager.expression : NamedArgument;
    import router.iface : BaseInterface, Packet, packet_free;
    import router.iface.ethernet : EthernetStation;
    import router.stream : Stream;

    static bool sources_ready;

    static final class LostTestStream : Stream
    {
        enum type_name = "lost-test-stream";
    nothrow @nogc:
        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!LostTestStream, id, flags);
        }
        override CompletionStatus startup()
            => sources_ready ? CompletionStatus.complete : CompletionStatus.continue_;
        override ptrdiff_t transmit(const(void)[] data)
        {
            _asked = true;
            return data.length;
        }
        void deliver(const(void)[] data)
        {
            incoming(data, getTime());
        }
        // an ASH RSTACK, then an ELM327 prompt
        override void update()
        {
            super.update();
            if (_asked && rx_handler)
            {
                _asked = false;
                incoming("\x1A\xC1\x02\x02\x9B\x7B\x7E>", getTime());
            }
        }
    private:
        bool _asked;
    }

    static final class LostTestStation : EthernetStation
    {
        enum type_name = "lost-test-station";
    nothrow @nogc:
        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!LostTestStation, id, flags);
        }
        override CompletionStatus startup()
            => sources_ready ? CompletionStatus.complete : CompletionStatus.continue_;
        override void medium_tx(Packet* packet) { packet_free(packet); }
    }

    static void pump(T)()
    {
        static if (T.collection_id == Stream.collection_id)
            Collection!Stream().update_all();
        else static if (T.collection_id == BaseInterface.collection_id)
            Collection!BaseInterface().update_all();
        else
            Collection!T().update_all();
    }

    static void settle(Types...)()
    {
        foreach (_; 0 .. 12)
            static foreach (T; Types)
                pump!T();
    }

    // how far the user gets before the loss: waiting on a source that never came up, or on a peer the fakes do not play
    enum Reach : ubyte { waiting, starting, running }

    static void check(T, S, string prop)(Reach reach, scope const NamedArgument[] config...)
    {
        foreach (disable; [false, true])
        {
            sources_ready = reach != Reach.waiting;
            S source = Collection!S().create("lost-test-source");
            T user = Collection!T().create("lost-test-user", ObjectFlags.none, NamedArgument(prop, source));
            foreach (ref arg; config)
                assert(!user.set(arg.name, arg.value).failed);
            settle!(S, T)();
            assert(source.running == sources_ready);
            assert(!(user.flags & ObjectFlags.invalid) && user.running == (reach == Reach.running), T.type_name);

            if (disable)
                user.disabled = true;
            source.destroy();
            settle!(S, T)();
            assert(user.flags & ObjectFlags.invalid, "still stopping, or waiting on what is gone");

            sources_ready = true;
            source = Collection!S().create("lost-test-source");
            user.disabled = false;
            settle!(S, T)();
            assert(!(user.flags & ObjectFlags.invalid) && user.running == (reach != Reach.starting), "did not take up the new one");

            user.destroy();
            source.destroy();
            settle!(S, T)();
        }
    }

    version (telnet)
    {
        import protocol.telnet.stream : TelnetStream;
        check!(TelnetStream, LostTestStream, "transport")(Reach.running);
    }
    version (ezsp)
    {
        import protocol.ezsp.ashv2 : ASHInterface;
        check!(ASHInterface, LostTestStream, "stream")(Reach.running);
    }
    version (cpc)
    {
        import protocol.cpc : CPCInterface;
        check!(CPCInterface, LostTestStream, "stream")(Reach.starting);
    }
    version (obd)
    {
        import protocol.obd.iface : OBDInterface;
        check!(OBDInterface, LostTestStream, "stream")(Reach.running);
    }
    version (modbus)
    {
        import protocol.modbus.iface : ModbusInterface;
        import protocol.modbus.node : ModbusNode;
        check!(ModbusInterface, LostTestStream, "stream")(Reach.waiting, NamedArgument("protocol", "rtu"));
        check!(ModbusInterface, LostTestStream, "stream")(Reach.running, NamedArgument("protocol", "rtu"));
        check!(ModbusNode, LostTestStation, "interface")(Reach.running);
    }
    import manager.log : LogSink;
    check!(LogSink, LostTestStream, "stream")(Reach.running);
    version (tesla_twc)
    {
        import protocol.tesla.master : TeslaTWCMaster;
        check!(TeslaTWCMaster, LostTestStation, "interface")(Reach.starting);
    }
    version (ip_stack)
    {
        import protocol.ip.address : IPAddress;
        import urt.inet : IPAddr, IPNetworkAddress;
        check!(IPAddress, LostTestStation, "interface")(Reach.running, NamedArgument("address", IPNetworkAddress(IPAddr(192, 0, 2, 1), 32)));
    }
    version (dhcp_client)
    {
        import protocol.dhcp.client : DHCPClient;
        check!(DHCPClient, LostTestStation, "interface")(Reach.starting);
    }
    version (vlan)
    {
        import router.iface.vlan : VLANInterface;
        check!(VLANInterface, LostTestStation, "interface")(Reach.running, NamedArgument("vlan", 10));
    }
    version (ble)
    {
        import protocol.ble.att : ATTError;
        import protocol.ble.client : BLEClient;
        import protocol.ble.iface : ATTOpcode, BLEFrame, BLEFrameKind, BLEInterface;
        import router.iface : MessageState;
        import router.iface.mac : MACAddress;
        import router.iface.packet : StackPacket;
        import router.iface.priority_queue : QueuedFrame;

        // accepts the connection, and has no attributes to discover
        static final class LostTestBLE : BLEInterface
        {
            enum type_name = "lost-test-ble";
        nothrow @nogc:
            ~this() {}
            this(CID id, ObjectFlags flags = ObjectFlags.none)
            {
                super(collection_type_info!LostTestBLE, id, flags);
            }
            override bool submit_frame(QueuedFrame* frame)
            {
                BLEFrame sent = frame.packet.hdr!BLEFrame;
                _queue.complete(frame.tag, MessageState.complete);
                if (sent.kind != BLEFrameKind.att)
                    return true;
                ubyte[5] refusal = [ ATTOpcode.error_rsp, sent.code, 0, 0, ATTError.attribute_not_found ];
                StackPacket p;
                ref reply = p.init!BLEFrame(refusal[]);
                reply.src = sent.dst;
                reply.dst = sent.src;
                reply.kind = BLEFrameKind.att;
                reply.code = ATTOpcode.error_rsp;
                on_incoming(&p.packet);
                return true;
            }
        }
        check!(BLEClient, LostTestBLE, "interface")(Reach.running, NamedArgument("peer", MACAddress(2, 0, 0, 0, 0, 1)));
    }
    version (wifi_sta)
    {
        import router.iface.wifi : WiFiInterface;
        import router.iface.wifi_sta : WLANInterface;

        static final class LostTestRadio : WiFiInterface
        {
            enum type_name = "lost-test-radio";
        nothrow @nogc:
            ~this() {}
            this(CID id, ObjectFlags flags = ObjectFlags.none)
            {
                super(collection_type_info!LostTestRadio, id, flags);
            }
            override CompletionStatus startup()
                => sources_ready ? CompletionStatus.complete : CompletionStatus.continue_;
        }
        static final class LostTestWLAN : WLANInterface
        {
            enum type_name = "lost-test-wlan";
        nothrow @nogc:
            ~this() {}
            this(CID id, ObjectFlags flags = ObjectFlags.none)
            {
                super(collection_type_info!LostTestWLAN, id, flags);
            }
            override int wire_send(const(ubyte)[])
                => 0;
        }
        check!(LostTestWLAN, LostTestRadio, "radio")(Reach.waiting, NamedArgument("ssid", "x"));
        check!(LostTestWLAN, LostTestRadio, "radio")(Reach.running, NamedArgument("ssid", "x"));
    }

    // where a protocol is a TODO beyond this point, all it can do is go on waiting
    static void check_startup(T, S, string prop)(bool recovers, scope const NamedArgument[] config...)
    {
        sources_ready = false;
        S source = Collection!S().create("lost-test-source");
        T user = Collection!T().create("lost-test-user", ObjectFlags.none, NamedArgument(prop, source));
        foreach (ref arg; config)
            assert(!user.set(arg.name, arg.value).failed);
        settle!(S, T)();
        assert(!(user.flags & ObjectFlags.invalid) && !user.running, T.type_name);
        source.destroy();
        settle!(S, T)();
        assert(!user.running);

        sources_ready = recovers;
        source = Collection!S().create("lost-test-source");
        settle!(S, T)();
        assert(!(user.flags & ObjectFlags.invalid) && user.running == recovers, T.type_name);
        user.destroy();
        source.destroy();
        settle!(S, T)();
    }
    version (telnet)
        check_startup!(TelnetStream, LostTestStream, "transport")(true);
    version (modbus)
        check_startup!(ModbusNode, LostTestStation, "interface")(true);
    version (ppp)
    {
        import protocol.ppp.client : PPPClient, PPPoEClient;
        import protocol.ppp.server : PPPoEServer, PPPServer;
        check_startup!(PPPClient, LostTestStream, "stream")(false);
        check_startup!(PPPServer, LostTestStream, "stream")(false);
        check_startup!(PPPoEClient, LostTestStation, "interface")(true, NamedArgument("protocol", "PPPoE"));
        check_startup!(PPPoEServer, LostTestStation, "interface")(false);
        check!(PPPoEClient, LostTestStation, "interface")(Reach.running, NamedArgument("protocol", "PPPoE"));

        static bool hears(PPPoEClient user, BaseInterface source)
        {
            foreach (ref s; __traits(getMember, source, "_subscribers"))
                if (s.recv_packet.ptr is cast(void*)user)
                    return true;
            return false;
        }

        // replaced under its name while the client waits for it, then while the client runs on it
        sources_ready = false;
        auto source = Collection!LostTestStation().create("lost-test-source");
        auto user = Collection!PPPoEClient().create("lost-test-user", ObjectFlags.none, NamedArgument("protocol", "PPPoE"), NamedArgument("interface", source));
        settle!PPPoEClient();
        assert(!user.running);
        sources_ready = true;
        foreach (_; 0 .. 2)
        {
            source.destroy();
            source = Collection!LostTestStation().create("lost-test-source");
            settle!PPPoEClient();
            assert(user.running && hears(user, source), "running, but deaf");
        }
        user.disabled = true;
        settle!PPPoEClient();
        assert(!hears(user, source));
        user.destroy();
        source.destroy();
        settle!PPPoEClient();
    }
    version (zigbee)
    {
        import protocol.ezsp.ashv2 : ASHInterface;
        import protocol.ezsp.client : EZSPClient;
        import protocol.zigbee.coordinator : ZigbeeCoordinator;
        import protocol.zigbee.iface : ZigbeeInterface;

        static bool serves(EZSPClient client, ZigbeeInterface user)
            => __traits(getMember, client, "_message_handler").ptr is cast(void*)user;

        sources_ready = true;
        auto ncp = Collection!LostTestStream().create("lost-test-ncp");
        auto client = Collection!EZSPClient().create("lost-test-source", ObjectFlags.none, NamedArgument("ash-stream", ncp));
        auto radio = Collection!ZigbeeInterface().create("lost-test-user", ObjectFlags.none, NamedArgument("ezsp-client", client));
        // never started: the test says when its network is up
        auto coordinator = Collection!ZigbeeCoordinator().alloc("lost-test-coordinator");
        assert(coordinator.iface(radio).succeeded);
        settle!(LostTestStream, EZSPClient, ZigbeeInterface)();
        assert(!client.running && !serves(client, radio));

        client.destroy();
        settle!(LostTestStream, EZSPClient, ZigbeeInterface)();
        assert(!(radio.flags & ObjectFlags.running) && radio.status_message == "Starting");

        client = Collection!EZSPClient().create("lost-test-source", ObjectFlags.none, NamedArgument("ash-stream", ncp));
        settle!(LostTestStream, EZSPClient, ZigbeeInterface)();
        assert(!client.running && !serves(client, radio));
        // the ASH frame that answers the version request: protocol 13, a coordinator
        ncp.deliver("\x1A\x01\x42\xA1\xA8\x59\x28\x15\xC6\xAB\x04\x7E");
        settle!(LostTestStream, EZSPClient, ZigbeeInterface)();
        assert(client.running && serves(client, radio) && !radio.running, "did not take up the new client");
        __traits(getMember, coordinator, "_ready") = true;
        settle!(LostTestStream, EZSPClient, ZigbeeInterface)();
        assert(radio.running);

        radio.destroy();
        settle!ZigbeeInterface();
        free(coordinator);
        client.destroy();
        ncp.destroy();
        settle!(LostTestStream, EZSPClient, ASHInterface)();
    }

    // an interface made for a stream goes with it, and one the user supplied stays
    static void check_owned(T, I, S, string stream_prop, string iface_prop)()
    {
        sources_ready = true;
        S source = Collection!S().create("lost-test-source");
        T user = Collection!T().create("lost-test-user", ObjectFlags.none, NamedArgument(stream_prop, source));
        settle!(S, I, T)();
        assert(Collection!I().get("lost-test-user"));
        source.destroy();
        settle!(S, I, T)();
        assert(!Collection!I().get("lost-test-user"), "outlived its stream");

        source = Collection!S().create("lost-test-source");
        settle!(S, I, T)();
        assert(Collection!I().get("lost-test-user"));

        I supplied = Collection!I().create("lost-test-supplied", ObjectFlags.none, NamedArgument("stream", source));
        assert(!user.set(iface_prop, Variant(supplied.name[])).failed);
        settle!(S, I, T)();
        assert(!Collection!I().get("lost-test-user"));
        assert(!user.set(stream_prop, Variant(source.name[])).failed);
        settle!(S, I, T)();
        assert(Collection!I().get("lost-test-supplied") is supplied, "not ours to destroy");

        user.destroy();
        supplied.destroy();
        source.destroy();
        settle!(S, I, T)();
        assert(!Collection!I().get("lost-test-user"));

        // only what the user made is its to destroy, not what took the name since
        foreach (up; [false, true])
        {
            sources_ready = up;
            source = Collection!S().create("lost-test-source");
            user = Collection!T().create("lost-test-user", ObjectFlags.none, NamedArgument(stream_prop, source));
            settle!(S, I, T)();
            I made = Collection!I().get("lost-test-user");
            assert(made && made.running == up);
            made.destroy();
            supplied = Collection!I().create("lost-test-user", ObjectFlags.disabled);
            assert(supplied && supplied !is made);
            settle!(S, I, T)();
            assert(Collection!I().get("lost-test-user") is supplied, "destroyed what took the name");
            user.destroy();
            settle!(S, I, T)();
            assert(Collection!I().get("lost-test-user") is supplied, "destroyed what took the name");
            supplied.destroy();
            source.destroy();
            settle!(S, I, T)();
            assert(Collection!I().item_count == 0, "leaked an interface");
        }
    }
    version (tesla_twc)
    {
        import protocol.tesla.iface : TeslaInterface;
        check_owned!(TeslaTWCMaster, TeslaInterface, LostTestStream, "stream", "interface")();
    }
    version (ezsp)
    {
        import protocol.ezsp.client : EZSPClient;
        check_owned!(EZSPClient, ASHInterface, LostTestStream, "ash-stream", "ash-interface")();
    }

    static void check_dialler(T)()
    {
        import manager.base : ActiveObject, StateSignal;

        static size_t watchers(Stream s)
            => __traits(getMember, s, "_subscribers").length;

        static Stream dialled(T user)
            => __traits(getMember, user, "_conn").get;

        static Stream dial(T user)
        {
            foreach (_; 0 .. 3)
                pump!T();
            assert(dialled(user));
            return dialled(user);
        }

        T user = Collection!T().create("lost-test-user", ObjectFlags.none, NamedArgument("remote", "127.0.0.1:9"));
        dial(user).destroy();
        assert(!dialled(user) && !user.stream);

        // a disabled stream stays in the collection after its user has moved on
        Stream[2] retired;
        foreach (ref s; retired)
        {
            s = dial(user);
            (cast(ActiveObject)s).set_remote_state(StateSignal.online);
            s.disabled = true;
            assert(!watchers(s) && !s.rx_handler, "still attached to what it let go of");
        }
        Stream current = dial(user);
        assert(current !is retired[0] && current !is retired[1]);
        retired[0].destroy();
        assert(dialled(user) is current && watchers(current), "a retired stream took its replacement down");

        user.destroy();
        pump!T();
        retired[1].destroy();
        pump!Stream();
        assert(!Collection!Stream().get("lost-test-user"));
    }
    static if (has!"tcp")
    {
        version (modbus)
        {
            check_dialler!ModbusInterface();

            // a save taken while connected restores the remote, not the stream it made
            auto modbus = Collection!ModbusInterface().create("lost-test-user", ObjectFlags.none, NamedArgument("remote", "127.0.0.1:9"));
            settle!ModbusInterface();
            assert(Collection!Stream().get("lost-test-user"));
            MutableString!0 saved;
            modbus.export_config(saved, ModbusInterface.path);
            modbus.destroy();
            settle!(Stream, ModbusInterface)();
            assert(!Collection!Stream().get("lost-test-user"));

            modbus = Collection!ModbusInterface().create("lost-test-user", ObjectFlags.disabled);
            auto session = g_app.console.createSession!StringSession();
            Variant result;
            assert(!g_app.console.execute(session, saved[], result));
            assert(session.getOutput().empty, session.getOutput());
            g_app.console.destroy_session(session);
            Collection!Session().update_all();
            modbus.disabled = false;
            settle!ModbusInterface();
            assert(modbus.remote == "127.0.0.1:9" && Collection!Stream().get("lost-test-user"), "did not dial again");
            modbus.destroy();
            settle!(Stream, ModbusInterface)();
        }
        version (http_client)
        {
            import protocol.http.client : HTTPClient;
            check_dialler!HTTPClient();
        }
        version (websocket)
        {
            import protocol.http.websocket : WebSocket;
            check_dialler!WebSocket();
        }
        version (tls)
        {
            import protocol.tls : TLSStream;
            check_dialler!TLSStream();
        }
    }
}
