module apps.ui;

version (ui):

public import apps.ui.widgets;
import apps.ui.layout;
import manager.console : Session;
version (fs)
{
    import manager.console.command : CommandCompletionState, CommandState;
    import manager.fs : FileTransfer, load_file;
}
import driver.display;
version (touch)
    import driver.touch;
import manager : g_app;
import manager.element : Access, Element, ElementLifecycleEvent, SampleUpdate,
    register_element_lifecycle_handler, unregister_element_lifecycle_handler, valid;
import manager.plugin;
import manager.signal;
import manager.series : DataFormat, ValueType, ValueClass, value_class;
import urt.array : Array;
import urt.mem : alloc, free;
import urt.mem.temp : tconcat;
import urt.meta.nullable : Nullable;
import urt.result : StringResult;
import urt.string : String, StringLit, make_string;
import urt.variant : Variant;
import urt.time : MonoTime, SysTime, getTime, msecs;

nothrow @nogc:

// The caller owns the tree and its strings until unmount; keep nodes at stable
// addresses during that time. The screen appears once a display is open.
void mount(ref Widget root)
{
    auto ui = &WidgetModule.module_state;
    ui.release_screen();
    ui.root = &root;
    version (touch) primary_touch.subscribe(&ui.contacts);
    ui.bind_elements(root);
    ui.refresh();
}

struct WidgetModule
{
    mixin DeclareStaticModule!"ui";
    static __gshared WidgetModule module_state;
nothrow @nogc:

    void init()
    {
        g_app.console.register_command!(backlight, "backlight")("/ui", &this);
        version (fs)
        {
            g_app.console.register_command!(load_screen, "load")("/ui", &this);
            g_app.console.register_command!(load_skin, "skin")("/ui", &this);
        }
        register_element_lifecycle_handler(&element_lifecycle);
        display_opened = &refresh;
        g_app.register_signal_provider(StringLit!"ui", signal_provider(&this));
    }

    void backlight(Session session, Nullable!uint level)
    {
        auto lamp = primary_display.backlight;
        if (!lamp.maximum)
            session.write_line("Backlight unavailable");
        else if (level && !lamp.set(level.value))
            session.write_line("Backlight setting failed (range 0..", lamp.maximum, ")");
        else
            session.write_line("Backlight ", lamp.level(), " / ", lamp.maximum);
    }

    bool show(const(char)[] source, out uint line)
    {
        auto screen = alloc!ScreenFile();
        if (!screen.parse(source))
        {
            line = screen.line_number;
            free(screen);
            return false;
        }
        mount(screen.root);
        document = screen;
        return true;
    }

    version (fs)
    {
        FileLoad load_screen(Session session, const(char)[] file)
            => alloc!FileLoad(session, file, &apply_screen);

        FileLoad load_skin(Session session, const(char)[] file)
            => alloc!FileLoad(session, file, &apply_skin);
    }

    void deinit()
    {
        display_opened = null;
        unregister_element_lifecycle_handler(&element_lifecycle);
        unmount();
    }

    void unmount()
    {
        release_screen();
        pressed.clear();
    }

    void refresh()
    {
        layout_dirty = false;
        if (root && primary_display.surface)
        {
            auto surface = primary_display.surface();
            draw(*root, surface);
            if (!animation_pending && marquee_frame(*root, *root, false))
            {
                animation_pending = true;
                g_app.schedule(getTime() + 40.msecs, &animate);
            }
        }
    }

    // Down captures once. Movement changes the armed appearance, never the owner.
    void pointer(ubyte id, uint x, uint y, bool down)
    {
        if (!root)
            return;
        auto over = hit(*root, x, y);
        uint screen = generation;
        Variant empty;
        foreach (i, ref p; pressed[])
        {
            if (p.id != id)
                continue;
            auto target = p.target;
            if (down)
            {
                p.x = x;
                p.y = y;
                if (!target)
                    return;
                if (target.kind == WidgetKind.slider)
                    slide(target, x);
                else if (p.inside != (over is target))
                {
                    p.inside = over is target;
                    reflect_press(target);
                }
                return;
            }

            bool twice = p.double_candidate;
            pressed.remove(i);
            if (!target)
                return;
            if (target.kind == WidgetKind.slider)
            {
                slide(target, x);
                if (screen == generation)
                {
                    Variant final_level = Variant(target.value);
                    emit(target.id, final_level, "drag-stop");
                }
                return;
            }

            reflect_press(target);
            emit(target.id, empty, "up");
            if (screen != generation || over !is target)
                return;
            Variant value;
            if (target.kind == WidgetKind.toggle)
            {
                value = Variant(!target.checked);
                if (!target.element_path.length)
                {
                    target.checked = value.asBool;
                    if (primary_display.surface)
                        update_toggle(*root, *target, primary_display.surface());
                }
                else if (!write_element(target, value) || screen != generation)
                    return;
            }
            if (target.kind == WidgetKind.button && target.element_path.length)
            {
                Variant command = Variant(true);
                if (!write_element(target, command) || screen != generation)
                    return;
            }
            last_click = twice || pressed.length ? null : target;
            double_deadline = getTime() + 300.msecs;
            last_x = x;
            last_y = y;
            emit(target.id, value, "click");
            if (screen == generation)
                emit(target.id, value);
            if (twice && screen == generation)
                emit(target.id, value, "dblclick");
            return;
        }

        if (!down)
            return;
        auto target = over && over.interactive ? over : null;
        uint dx = x > last_x ? x - last_x : last_x - x;
        uint dy = y > last_y ? y - last_y : last_y - y;
        bool twice = target && target is last_click && !pressed.length &&
            getTime() <= double_deadline && dx <= 8 && dy <= 8;
        last_click = null;
        pressed ~= Press(id, target, x, y, target !is null, twice);
        if (!target)
            return;
        if (target.kind == WidgetKind.slider)
        {
            Variant start_level = Variant(target.value);
            emit(target.id, start_level, "drag-start");
            if (screen == generation)
                slide(target, x);
        }
        else
        {
            reflect_press(target);
            emit(target.id, empty, "down");
        }
    }

    StringResult validate(ref const SignalUri uri) const
    {
        if (!uri.body.length || uri.query.length)
            return StringResult("expected ui:<widget-id>");
        return StringResult.success;
    }

    StringResult subscribe(ref const SignalUri uri, SignalSink sink, out SignalSub handle)
    {
        auto ok = validate(uri);
        if (!ok)
            return ok;
        auto s = alloc!WidgetSub();
        s.source = tconcat("ui:", uri.body).make_string();
        s.sink = sink;
        sinks ~= s;
        handle = s;
        return StringResult.success;
    }

    void unsubscribe(SignalSub handle)
    {
        foreach (i, s; sinks[])
            if (s is handle)
            {
                if (dispatch_depth)
                    sinks[][i] = null;
                else
                    sinks.remove(i);
                free(s);
                return;
            }
    }

    SysTime next_run(SignalSub) const { return SysTime(); }

private:
    struct ElementBinding
    {
        Widget* widget;
        Element* element;
        const(char)[] caption;
        String label;
    }

    struct Press
    {
        ubyte id;
        Widget* target;
        uint x, y;
        bool inside, double_candidate;
    }

    Widget* root;
    Array!ElementBinding bindings;
    bool layout_dirty;
    ScreenFile* document;
    bool animation_pending;
    Array!WidgetSub sinks;
    uint dispatch_depth;
    uint generation;
    Widget* last_click;
    MonoTime double_deadline;
    uint last_x, last_y;
    Array!Press pressed;

    version (fs)
    {
        void apply_screen(Session session, const(char)[] source)
        {
            uint line;
            if (!show(source, line))
            {
                if (line)
                    session.write_line("Invalid screen at line ", line);
                else
                    session.write_line("Screen file is empty or too large");
            }
            else if (!primary_display.surface)
                session.write_line("The screen will show when a display opens");
        }

        void apply_skin(Session session, const(char)[] source)
        {
            Skin skin;
            if (!parse_skin(source, skin))
                return session.write_line("Invalid UI skin");
            ui_skin = skin;
            refresh();
        }
    }

    void release_screen()
    {
        if (root)
        {
            version (touch) primary_touch.unsubscribe(&contacts);
            if (animation_pending)
            {
                g_app.cancel(&animate);
                animation_pending = false;
            }
            ++generation;
            // Fingers still down belong to no widget on the next screen.
            foreach (ref p; pressed[])
                if (p.target)
                {
                    p.target.held = false;
                    p.target = null;
                }
            last_click = null;
            foreach (ref binding; bindings[])
            {
                if (binding.element)
                    binding.element.unsubscribe(&element_changed);
                binding.widget.text = binding.caption;
            }
            bindings.clear();
            root = null;
            if (document)
            {
                free(document);
                document = null;
            }
        }
    }

    void animate(MonoTime)
    {
        animation_pending = root && primary_display.surface &&
            marquee_frame(*root, *root, true);
        if (animation_pending)
            g_app.schedule(getTime() + 40.msecs, &animate);
    }

    void bind_elements(ref Widget widget)
    {
        if (widget.element_path.length)
        {
            ElementBinding binding;
            binding.widget = &widget;
            binding.caption = widget.text;
            binding.element = g_app.find_element(widget.element_path);
            bindings ~= binding;
            if (binding.element)
                binding.element.subscribe(&element_changed);
            sync_element(bindings.back(), false);
        }
        foreach (ref child; widget.children)
            bind_elements(child);
    }

    void element_lifecycle(Element* element, ElementLifecycleEvent event)
    {
        foreach (ref binding; bindings[])
        {
            if (event == ElementLifecycleEvent.destroyed && binding.element is element)
            {
                binding.element.unsubscribe(&element_changed);
                binding.element = null;
                sync_element(binding);
            }
            else if (event == ElementLifecycleEvent.created && !binding.element &&
                     g_app.find_element(binding.widget.element_path) is element)
            {
                binding.element = element;
                element.subscribe(&element_changed);
                sync_element(binding);
            }
        }
        if (layout_dirty)
            refresh();
    }

    void element_changed(ref const SampleUpdate update)
    {
        foreach (ref binding; bindings[])
            if (binding.element is update.element)
                sync_element(binding);
        if (layout_dirty)
            refresh();
    }

    void sync_element(ref ElementBinding binding, bool repaint = true)
    {
        auto widget = binding.widget;
        Variant value;
        if (binding.element && (binding.element.access & Access.read))
            value = binding.element.record_value();
        DisplaySurface surface;
        if (repaint && primary_display.surface)
            surface = primary_display.surface();
        switch (widget.kind)
        {
            case WidgetKind.when:
                bool hidden;
                if (widget.match == "present")
                    hidden = value.isNull;
                else if (widget.match == "missing")
                    hidden = !value.isNull;
                else
                    hidden = value.isNull || (value.isString ? value.asString : tconcat(value)) != widget.match;
                if (widget.hidden == hidden)
                    return;
                widget.hidden = hidden;
                if (repaint)
                    layout_dirty = true;
                break;
            case WidgetKind.label:
                auto caption = binding.caption.length ? tconcat(binding.caption, ": ") : null;
                const(char)[] text;
                if (widget.numeric_caption)
                {
                    double number = value.isQuantity ? value.asQuantity!double.value :
                        value.isNumber ? value.asDouble : double.nan;
                    text = "--";
                    if (number > -100_000 && number < 100_000)
                    {
                        uint tenths = cast(uint)((number < 0 ? -number : number) * 10 + 0.5);
                        text = tconcat(number < 0 ? "-" : "", tenths / 10, ".", tenths % 10);
                    }
                }
                else
                    text = value.isNull ? tconcat(caption, "--") : tconcat(caption, value);
                if (widget.text == text)
                    return;
                binding.label = text.make_string();
                widget.text = binding.label[];
                if (surface.submit)
                    update_label(*root, *widget, surface);
                break;
            case WidgetKind.toggle:
                bool checked = value.isBool && value.asBool;
                if (widget.checked == checked)
                    return;
                widget.checked = checked;
                if (surface.submit)
                    update_toggle(*root, *widget, surface);
                break;
            case WidgetKind.slider:
                auto previous = widget.value;
                auto number = value.isNumber && !value.isQuantity ? value.asDouble : 0;
                widget.value = number >= 100 ? 100 : number > 0 ? cast(uint)number : 0;
                if (surface.submit && previous != widget.value)
                    update_slider(*root, *widget, surface, previous);
                break;
            default: break;
        }
    }

    bool write_element(Widget* widget, ref const Variant value)
    {
        foreach (ref binding; bindings[])
            if (binding.widget is widget)
            {
                auto element = binding.element;
                if (!element || !(element.access & Access.write) || !element.format.valid)
                    return false;
                auto format = element.data_format();
                if (!format.is_scalar || format.desc != DataFormat.Desc.none)
                    return false;
                if (widget.kind == WidgetKind.slider ? format.type.value_class == ValueClass.exact :
                    format.type != ValueType.bool_)
                    return false;
                return element.try_set(value) is null;
            }
        return false;
    }

    void slide(Widget* target, uint x)
    {
        if (!shown(*root, target))
            return;
        auto b = target.bounds;
        uint position = x <= b.x ? 0 : x - b.x;
        if (position >= b.width)
            position = b.width - 1;
        uint value = b.width < 2 ? 0 : cast(uint)(cast(ulong)position * 100 / (b.width - 1));
        uint previous = target.value;
        if (previous == value)
            return;
        Variant payload = Variant(value);
        uint screen = generation;
        if (target.element_path.length)
        {
            if (!write_element(target, payload) || screen != generation)
                return;
        }
        else
        {
            target.value = value;
            if (primary_display.surface)
                update_slider(*root, *target, primary_display.surface(), previous);
        }
        emit(target.id, payload, "change");
        if (screen == generation)
            emit(target.id, payload);
    }

    void reflect_press(Widget* button)
    {
        if (!button || button.kind == WidgetKind.slider)
            return;
        bool held;
        foreach (ref contact; pressed[])
            if (contact.target is button && contact.inside)
            {
                held = true;
                break;
            }
        if (button.held == held)
            return;
        button.held = held;
        if (primary_display.surface)
            paint_press(*button, primary_display.surface(), root);
    }

    version (touch)
    void contacts(scope const(TouchContact)[] report)
    {
        foreach (c; report)
            pointer(c.id, c.x, c.y, true);
        size_t i;
        while (i < pressed.length)
        {
            auto p = pressed[i];
            bool active;
            foreach (c; report)
                if (c.id == p.id)
                {
                    active = true;
                    break;
                }
            if (active)
                ++i;
            else
                pointer(p.id, p.x, p.y, false);
        }
    }

    void emit(const(char)[] id, ref const Variant value, const(char)[] phase = null)
    {
        if (!id.length || !sinks.length)
            return;
        // Keep the source alive even if a sink unsubscribes itself or changes screens.
        String source;
        foreach (s; sinks[])
            if (s && s.source[].length == 3 + id.length + (phase.length ? 1 + phase.length : 0) &&
                s.source[][3 .. 3 + id.length] == id &&
                (!phase.length || (s.source[][3 + id.length] == '/' && s.source[][$ - phase.length .. $] == phase)))
            {
                source = s.source;
                break;
            }
        if (!source.ptr)
            return;
        SignalEvent event = { source: source[], value: value };
        auto when = getTime();
        ++dispatch_depth;
        foreach (i; 0 .. sinks.length)
        {
            auto s = sinks[i];
            if (s && s.source[] == event.source)
                s.sink(when, event);
        }
        --dispatch_depth;
        if (!dispatch_depth)
            for (size_t i = sinks.length; i > 0; --i)
                if (!sinks[i - 1])
                    sinks.remove(i - 1);
    }
}

version (fs)
final class FileLoad : CommandState
{
nothrow @nogc:

    this(Session session, const(char)[] path, void delegate(Session, const(char)[]) nothrow @nogc apply)
    {
        super(session);
        _path = path.make_string();
        _apply = apply;
        load_file(_transfer, _path[]);
    }

    ~this()
    {
        free(_transfer.data);
    }

    override CommandCompletionState update()
    {
        if (_transfer.pending)
            return _cancelled ? CommandCompletionState.cancel_pending : CommandCompletionState.in_progress;
        if (_cancelled)
            return CommandCompletionState.cancelled;
        if (_transfer.result)
            _apply(session, cast(const(char)[])_transfer.data);
        else
            session.write_line("Cannot read ", _path);
        return CommandCompletionState.finished;
    }

    override void request_cancel()
    {
        _cancelled = true;
    }

private:
    FileTransfer _transfer;
    String _path;
    void delegate(Session, const(char)[]) nothrow @nogc _apply;
    bool _cancelled;
}

private final class WidgetSub : SignalSub
{
    String source;
    SignalSink sink;
    override ISignalProvider provider() nothrow @nogc
        => signal_provider(&WidgetModule.module_state);
}

unittest
{
    WidgetModule ui;
    Widget[2] buttons = [Widget(WidgetKind.button, "A", "a"), Widget(WidgetKind.toggle, "B", "b")];
    Widget root = Widget(WidgetKind.row, null, null, buttons[]);
    layout(root, DisplayRect(0, 0, 40, 12));
    ui.root = &root;
    SignalUri uri;
    assert(parse_signal_uri("ui:a", uri));
    static struct Probe
    {
        WidgetModule* ui;
        SignalSub sub;
        SignalSub toggle_sub;
        uint clicks;
        bool toggled;
        void activated(MonoTime when, ref const SignalEvent event) nothrow @nogc
        {
            assert(event.source == "ui:a");
            ++clicks;
            ui.unsubscribe(sub);
        }
        void changed(MonoTime when, ref const SignalEvent event) nothrow @nogc
        {
            assert(event.source == "ui:b");
            toggled = event.value.asBool;
        }
    }
    Probe probe = Probe(&ui);
    assert(ui.subscribe(uri, &probe.activated, probe.sub));
    assert(parse_signal_uri("ui:b", uri));
    assert(ui.subscribe(uri, &probe.changed, probe.toggle_sub));
    ui.pointer(1, 3, 2, true);
    ui.pointer(2, 25, 2, true);
    ui.pointer(2, 25, 2, false);
    assert(buttons[1].checked && probe.toggled);
    ui.pointer(1, 25, 2, false);
    assert(!probe.clicks);
    ui.pointer(3, 3, 2, true);
    ui.pointer(3, 3, 2, false);
    ui.pointer(3, 3, 2, true);
    ui.pointer(3, 3, 2, false);
    assert(probe.clicks == 1);
    ui.unsubscribe(probe.toggle_sub);
}

version (touch) unittest
{
    static struct Panel
    {
        ubyte[64] pixels;
        uint presents;
        DisplaySurface surface() nothrow @nogc return
        {
            return DisplaySurface(pixels[], 32, 16, 32, PixelFormat.mono_page_lsb, &present);
        }
        void present(DisplayRect r) nothrow @nogc
        {
            if (!presents)
                assert(r == DisplayRect(0, 0, 32, 16));
            else if (presents == 3)
                assert(r == DisplayRect(3, 6, 3, 3));
            else
                assert(r == DisplayRect(1, 13, 30, 2));
            ++presents;
        }
    }
    Panel panel;
    auto saved = primary_display;
    primary_display = DisplayBackend(&panel.surface);
    scope (exit) primary_display = saved;
    Widget toggle = Widget(WidgetKind.toggle, "Grid", "grid");
    mount(toggle);
    scope (exit) WidgetModule.module_state.unmount();
    TouchContact[1] down = [TouchContact(5, 3, 2)];
    auto idle = panel.pixels;
    primary_touch.publish(down[]);
    assert(!toggle.checked && toggle.held && panel.pixels != idle);
    primary_touch.publish(null);
    assert(toggle.checked && !toggle.held && panel.presents == 4);
    assert((panel.pixels[33] & 0x60) == (idle[33] & 0x60));
}

unittest
{
    static struct Panel
    {
        ubyte[20 * 16 * 2] pixels;
        DisplayRect damage;
        DisplaySurface surface() nothrow @nogc return
        {
            return DisplaySurface(pixels[], 20, 16, 40, PixelFormat.rgb565_le, &submit);
        }
        void submit(DisplayRect r) nothrow @nogc { damage = r; }
    }
    Panel panel;
    auto saved_display = primary_display;
    primary_display = DisplayBackend(&panel.surface);
    scope (exit) primary_display = saved_display;
    auto ui = &WidgetModule.module_state;
    uint line;
    assert(ui.show("slider level 50", line));
    scope (exit) ui.unmount();

    static struct Listener
    {
        uint count;
        long last;
        void changed(MonoTime, ref const SignalEvent event) nothrow @nogc
        {
            ++count;
            last = event.value.asLong;
        }
    }
    Listener listener;
    SignalUri uri;
    assert(parse_signal_uri("ui:level", uri));
    SignalSub sub;
    assert(ui.subscribe(uri, &listener.changed, sub));
    scope (exit) ui.unsubscribe(sub);
    ui.pointer(1, 0, 8, true);
    ui.pointer(1, 35, 8, true);
    ui.pointer(1, 35, 8, false);
    assert(listener.count == 2 && listener.last == 100);
    assert(panel.damage == DisplayRect(0, 5, 20, 5));
    assert(!ui.show("row\nunknown", line) && line == 2 && ui.root.children[0].value == 100);

    ui.pointer(1, 0, 8, true);
    assert(ui.show("slider level 50", line));
    ui.pointer(1, 19, 8, true);
    ui.pointer(1, 19, 8, false);
    assert(ui.root.children[0].value == 50);
    ui.pointer(1, 19, 8, true);
    ui.pointer(1, 19, 8, false);
    assert(ui.root.children[0].value == 100);

    ui.pointer(1, 19, 8, true);
    ui.root.hidden = true;
    ui.pointer(1, 0, 8, true);
    ui.pointer(1, 0, 8, false);
    ui.root.hidden = false;
    assert(ui.root.children[0].value == 100);

    display_opened = &ui.refresh;
    scope (exit) display_opened = null;
    primary_display = DisplayBackend.init;
    assert(ui.show("slider level 50", line));
    panel.damage = DisplayRect();
    open_display(DisplayBackend(&panel.surface));
    assert(panel.damage == DisplayRect(0, 0, 20, 16));

    Widget scroll = Widget(WidgetKind.scroll, "A long scrolling line");
    draw(scroll, panel.surface());
    auto before = panel.pixels;
    assert(marquee_frame(scroll, scroll, true));
    assert(scroll.value == 1 && panel.pixels != before && panel.damage == DisplayRect(0, 4, 20, 8));
}

unittest
{
    Widget[2] buttons = [Widget(WidgetKind.button, "A", "a"), Widget(WidgetKind.slider, null, "b")];
    Widget root = Widget(WidgetKind.row, null, null, buttons[]);
    layout(root, DisplayRect(0, 0, 100, 20));
    WidgetModule ui;
    ui.root = &root;
    static struct Trace
    {
        const(char)[][13] events;
        long[13] levels;
        size_t count;
        void record(MonoTime, ref const SignalEvent e) nothrow @nogc
        {
            events[count] = e.source;
            levels[count++] = e.value.isNumber ? e.value.asLong : -1;
        }
    }
    Trace trace;
    static immutable string[7] names = ["ui:a/down", "ui:a/up", "ui:a/click", "ui:a/dblclick",
                       "ui:b/drag-start", "ui:b/change", "ui:b/drag-stop"];
    SignalSub[names.length] subs;
    foreach (i, name; names)
    {
        SignalUri uri;
        assert(parse_signal_uri(name, uri) && ui.subscribe(uri, &trace.record, subs[i]));
    }
    scope (exit) foreach (sub; subs) ui.unsubscribe(sub);
    ui.pointer(0, 2, 8, true);
    assert(buttons[0].held);
    ui.pointer(0, 72, 8, true);
    assert(!buttons[0].held && trace.count == 1 && !buttons[1].value);
    ui.pointer(0, 3, 8, true);
    assert(buttons[0].held);
    ui.pointer(0, 3, 8, false);
    assert(!buttons[0].held);
    ui.pointer(2, 4, 8, true);
    ui.pointer(2, 4, 8, false);
    assert(trace.events[0 .. 7] == [names[0], names[1], names[2], names[0], names[1], names[2], names[3]]);
    ui.pointer(3, 4, 8, true);
    ui.pointer(3, 70, 8, false);
    assert(trace.count == 9 && trace.events[8] == names[1]);
    ui.pointer(3, 50, 8, true);
    ui.pointer(3, 99, 8, true);
    ui.pointer(3, 99, 8, false);
    assert(trace.events[9 .. 12] == names[4 .. 7]);
    assert(trace.levels[9 .. 12] == [0, 100, 100]);
}

unittest
{
    import manager.series : register_value_format;
    Widget[2] widgets = [Widget(WidgetKind.label, "Enabled"), Widget(WidgetKind.toggle, "Enable", "enable")];
    widgets[1].element_path = "ui-test.enabled";
    Widget root = Widget(WidgetKind.column, null, null, widgets[]);
    layout(root, DisplayRect(0, 0, 128, 64));
    Element element;
    WidgetModule ui;
    ui.root = &root;
    scope (exit) ui.unmount();

    ui.bindings ~= WidgetModule.ElementBinding(&widgets[0], null, widgets[0].text);
    ui.sync_element(ui.bindings[0], false);
    assert(widgets[0].text == "Enabled: --");

    element.format = register_value_format!bool();
    element.access = Access.read_write;
    element.value(false);
    ui.bindings[0].element = &element;
    ui.bindings ~= WidgetModule.ElementBinding(&widgets[1], &element, widgets[1].text);
    ui.pointer(1, 10, 48, true);
    ui.pointer(1, 10, 48, false);
    assert(element.record_value().asBool);
    SampleUpdate update;
    update.element = &element;
    ui.element_changed(update);
    assert(widgets[1].checked && widgets[0].text == tconcat("Enabled: ", element.record_value()));

    element.access = Access.read;
    ui.pointer(1, 10, 48, true);
    ui.pointer(1, 10, 48, false);
    assert(element.record_value().asBool && widgets[1].checked);
}
