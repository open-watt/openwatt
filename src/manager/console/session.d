module manager.console.session;

import urt.array;
import urt.file;
import urt.lifetime;
import urt.log;
import urt.map;
import urt.mem;
import urt.mem.pagepool : Page, PageWaiter, page_alloc, page_free, page_free_generation, page_unwait, page_wait;
import urt.mem.reclaim;
import urt.result;
import urt.string;
import urt.string.ansi;
import urt.time;
import urt.util;
import urt.variant;

import manager;
import manager.base;
import manager.collection;
import manager.console;
import manager.features;
import manager.plugin;

import router.stream;

nothrow @nogc:


enum default_console_session_name = "default";


enum ClientFeatures : ushort
{
    none = 0,

    crlf = 1 << 1,          // Client recognises CR-LF for newline
    linemode = 1 << 2,      // Client uses line-mode
    escape = 1 << 3,        // Client can parse control sequences
    cursor = 1 << 4,        // Client supports cursor movement
    format = 1 << 5,        // Client supports screen formatting
    textattrs = 1 << 6,     // Client supports text attributes
    gfx = 1 << 7,           // Client supports graphics
    basiccolour = 1 << 8,   // Client supports color
    fullcolour = 1 << 9,    // Client supports full color
    resize = 1 << 10,       // Client supports terminal resizing
    mouse = 1 << 11,        // Client supports mouse events
    utf8 = 1 << 12,         // Client supports UTF-8

    nvt = crlf,
    vt100 = escape | cursor | format | textattrs | gfx,
    ansi = escape | cursor | format | textattrs | basiccolour | utf8,
    xterm = ansi | gfx | fullcolour | mouse | resize | utf8,
    windows = crlf | cursor | format | textattrs | basiccolour | resize | utf8,
}


version (cli)
{
    enum TerminalProfile : ubyte
    {
        dumb,
        nvt,
        vt100,
        ansi,
        xterm,
        windows,
    }


    ClientFeatures terminal_features(TerminalProfile profile) pure
    {
        final switch (profile)
        {
            case TerminalProfile.dumb:
            case TerminalProfile.nvt:
                return ClientFeatures.nvt;
            case TerminalProfile.vt100:
                return cast(ClientFeatures)(ClientFeatures.vt100 | ClientFeatures.crlf);
            case TerminalProfile.ansi:
                return cast(ClientFeatures)(ClientFeatures.ansi | ClientFeatures.crlf);
            case TerminalProfile.xterm:
                return cast(ClientFeatures)(ClientFeatures.xterm | ClientFeatures.crlf);
            case TerminalProfile.windows:
                return ClientFeatures.windows;
        }
    }
}

// Out-of-band terminal events delivered via TerminalChannel
enum TerminalEvents : ubyte
{
    none             = 0,
    resized          = 1 << 0,
    features_changed = 1 << 1,
    interrupt        = 1 << 2,
}

// Side-channel between a protocol-aware stream and a Session.
// Carries terminal state that doesn't belong in the data path.
struct TerminalChannel
{
    uint width = 80;
    uint height = 24;
    ClientFeatures features;
    const(char)[] terminal_type;
    TerminalEvents pending_events;
}

// expands a CRLF terminal's bare newlines; each may double, so half the grant carries payload and half is room
struct CrlfFilter
{
nothrow @nogc:
    SendHandler inner;
    bool after_cr;

    Page* produce(ref const TxRequest req, out TxStatus status)
    {
        size_t grant = req.bytes < max_tx_page ? req.bytes : max_tx_page;
        Page* page = inner(TxRequest(grant / 2, req.deadline, req.headroom, req.tailroom + grant - grant / 2), status);
        if (page)
            page.length = cast(ushort)expand_newlines((cast(char*)page)[page.offset .. page.offset + 2 * page.length], page.length, after_cr);
        return page;
    }
}

// expands bare newlines in the first n bytes to crlf in place, buf holding 2n; after_cr carries across calls
size_t expand_newlines(char[] buf, size_t n, ref bool after_cr) pure
{
    size_t bare;
    bool prev_cr = after_cr;
    foreach (c; buf[0 .. n])
    {
        if (c == '\n' && !prev_cr)
            ++bare;
        prev_cr = c == '\r';
    }
    size_t to = n + bare;
    for (size_t from = n; from > 0; --from)
    {
        char c = buf[from - 1];
        buf[--to] = c;
        if (c == '\n' && !(from > 1 ? buf[from - 2] == '\r' : after_cr))
            buf[--to] = '\r';
    }
    after_cr = prev_cr;
    return n + bare;
}

unittest
{
    bool after_cr;
    char[16] buf = void;
    buf[0 .. 6] = "a\nb\r\nc";
    assert(buf[0 .. expand_newlines(buf[], 6, after_cr)] == "a\r\nb\r\nc" && !after_cr);
    buf[0 .. 2] = "x\r";
    assert(buf[0 .. expand_newlines(buf[], 2, after_cr)] == "x\r" && after_cr);
    buf[0 .. 2] = "\ny";
    assert(buf[0 .. expand_newlines(buf[], 2, after_cr)] == "\ny" && !after_cr, "a crlf split between reads stays one");
    buf[0 .. 2] = "\n\n";
    assert(buf[0 .. expand_newlines(buf[], 2, after_cr)] == "\r\n\r\n");
}

class Session : ActiveObject
{
    version (cli)
        alias Properties = AliasSeq!(Prop!("stream", stream),
                                     Prop!("profile", profile),
                                     Prop!("history", history),
                                     Prop!("initial-command", initial_command));
nothrow @nogc:

    ~this() {}

    enum type_name = "console-session";
    enum path = "/console/session";
    enum collection_id = CollectionType.console_session;
    enum syncable = false;
    enum max_history_entries = 50;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        this(id, flags, g_app.console);
    }

    this(CID id, ObjectFlags flags, ref Console console)
    {
        super(collection_type_info!Session, id, flags);
        _console = &console;
        version (cli)
            _prompt_suffix = "> ";
        _cur_scope = console.root;
        version (cli)
            set_prompt(console.get_prompt());
    }

    final inout(Stream) stream() inout pure
        => _stream;
    final void stream(Stream value)
    {
        if (_stream.get is value)
            return;
        unsubscribe_stream();
        _stream = value;
        version (cli)
            mark_set!(typeof(this), "stream")();
        restart();
    }

    version (cli)
    {
        final TerminalProfile profile() const pure
            => _profile;
        final void profile(TerminalProfile value)
        {
            _profile = value;
            _profile_set = true;
            _features = terminal_features(value);
            _features_override = true;
            mark_set!(typeof(this), "profile")();
        }

        final ref const(String) history() const pure
            => _history_path;
        final void history(String value)
        {
            if (_history_path == value)
                return;
            _history_path = value.move;
            mark_set!(typeof(this), "history")();
            restart();
        }

        final ref const(String) initial_command() const pure
            => _initial_command;
        final void initial_command(String value)
        {
            if (_initial_command == value)
                return;
            _initial_command = value.move;
            mark_set!(typeof(this), "initial-command")();
            restart();
        }
    }

    final bool attached() const pure
        => _started && !_close_requested && !_destroy_requested;

    final bool is_attached() const pure
        => attached();

    final override bool validate() const pure
    {
        version (cli)
            return (_stream !is null && _profile_set) || (_flags & ObjectFlags.dynamic);
        else
            return (_flags & ObjectFlags.dynamic) != 0;
    }

    final override CompletionStatus startup()
    {
        Stream s = _stream;
        if (s)
        {
            if (!s.running)
                return CompletionStatus.continue_;

            s.subscribe(&stream_state_change);
            _stream_subscribed = true;
        }

        _close_requested = false;
        _destroy_requested = false;
        _closing = false;
        _started = true;
        version (cli)
        {
            _show_prompt = false;

            static if (has!"telnet")
            {
                import protocol.telnet.stream : TelnetStream;
                _nvt_input = dyn_cast!TelnetStream(s) !is null;
            }
            rebuild_prompt();

            if (s)
            {
                auto term = s.terminal_channel();
                if (term)
                {
                    if (!_profile_set)
                        _features = term.features;
                    _width = cast(ushort)term.width;
                    _height = cast(ushort)term.height;
                }
            }

            if (!_history_path.empty)
                load_history(_history_path[]);
            if (!_initial_command.empty)
            {
                Array!char command;
                command ~= _initial_command[];
                if (!_console.execute_script(this, command.move))
                    return CompletionStatus.error;
            }
            if (!(_flags & ObjectFlags.dynamic))
                show_prompt(true);
            if (s)
                s.rx_handler(&stream_rx);
        }
        else if (s)
        {
            if (auto term = s.terminal_channel())
                take_terminal(term);
            s.rx_handler(&stream_rx);
        }
        return CompletionStatus.complete;
    }

    final override CompletionStatus shutdown()
    {
        unsubscribe_stream();

        if (_current_command)
        {
            _current_command.request_cancel();
            if (_current_command.update() < CommandCompletionState.finished)
                return CompletionStatus.continue_;
            free(_current_command);
            _current_command = null;
        }

        version (cli)
        {
            close_history();
            _buffer.clear();
            _position = 0;
            _suggestion_pending = false;
            _history.clear();
            _history_cursor = 0;
            _history_head.clear();
        }
        else
        {
            _line.clear();
            _input.clear();
            _discarding = false;
        }
        _cur_scope = _console.root;
        _executing_context = null;
        _session_locals.clear();
        _return_value = Variant();
        _returning = false;
        _closing = false;
        _started = false;

        Stream s = _stream;
        if ((_flags & ObjectFlags.dynamic) && s &&
            (s.flags & ObjectFlags.dynamic) && !(s.flags & ObjectFlags.disabled))
            s.destroy();

        return CompletionStatus.complete;
    }

    final override void update()
    {
        version (cli)
        {
            if (_stream)
                poll_terminal_events();
        }
        else if (_stream)
        {
            auto term = _stream.terminal_channel();
            if (term && term.pending_events)
            {
                if ((term.pending_events & TerminalEvents.interrupt) && _current_command)
                    _current_command.request_cancel();
                term.pending_events = TerminalEvents.none;
                take_terminal(term);
            }
        }

        // Poll async command completion
        if (_current_command)
        {
            CommandCompletionState state = _current_command.update();
            if (state >= CommandCompletionState.finished)
            {
                CommandState commandData = _current_command;
                _current_command = null;

                echo_result(commandData.result);
                version (cli)
                    command_finished(commandData, state);
                free(commandData);

                if (_closing)
                {
                    _closing = false;
                    finish_close();
                    return;
                }

                version (cli)
                {
                    MutableString!0 input = take_input();
                    receive_input(input[]);
                }
                else
                    run_input();
            }
        }
    }

    final bool is_idle() const pure
        => _current_command is null;

    final void close_session()
    {
        if (_current_command)
        {
            _current_command.request_cancel();

            if (_current_command.update() >= CommandCompletionState.finished)
            {
                free(_current_command);
                _current_command = null;
            }
            else
            {
                _closing = true;
                return;
            }
        }

        finish_close();
    }

    final void request_destroy()
    {
        if (_destroy_requested)
            return;
        _destroy_requested = true;
        destroy();
    }

    final ushort width() const pure
        => _width;
    final ushort height() const pure
        => _height;
    final ClientFeatures features() const pure
        => _features;
    final const(char)[] terminal_type()
    {
        if (!_stream)
            return null;
        auto term = _stream.terminal_channel();
        return term ? term.terminal_type : null;
    }

    final bool write_raw(const(void)[] data)
        => _stream && commit(cast(const(char)[])data, false, true);

    // a write the caller keeps and retries until the stream has taken what is held, so a refusal is not a loss
    final bool offer_output(const(char)[] text, bool newline)
    {
        if (chain_bytes(_text) >= max_tx_page || !enqueue(text, newline, false))
            return false;
        arm_output();
        return true;
    }

    bool write_output(const(char)[] text, bool newline)
    {
        if (!_stream)
        {
            import urt.log : writeInfo;
            while (text.length > 0)
            {
                const(char)[] line = text.split!('\n', false);
                if (line.length > 0 && line[$ - 1] == '\r')
                    line = line[0 .. $ - 1];
                if (line.length > 0)
                    writeInfo("session: ", line);
            }
            return true;
        }
        return commit(text, newline);
    }

    pragma(inline, true) void write(Args...)(ref Args args)
        if (Args.length == 1 && is(Args[0] : const(char)[]))
    {
        write_output(args[0], false);
    }

    void write(Args...)(auto ref Args args)
        if (Args.length != 1 || !is(Args[0] : const(char)[]))
    {
        import urt.string.format;

        char[1024] text;
        write_output(concat(text, forward!args), false);
    }

    pragma(inline, true) void write_line(Args...)(auto ref Args args)
        if (Args.length == 1 && is(Args[0] : const(char)[]))
    {
        write_output(args[0], true);
    }

    void write_line(Args...)(auto ref Args args)
        if (Args.length != 1 || !is(Args[0] : const(char)[]))
    {
        static if (Args.length == 1)
        {
            import urt.mem.temp : tconcat;
            write_output(tconcat(forward!args), true);
        }
        else
        {
            import urt.string.format : ConcatArg, concat_mask, make_concat_args;

            ConcatArg[Args.length] packed = void;
            make_concat_args(args, packed.ptr);
            write_packed_line(packed.ptr, concat_mask!Args);
        }
    }

    void writef(Args...)(const(char)[] format, auto ref Args args)
    {
        import urt.string.format;

        write_output(tformat(format, forward!args), false);
    }

    // the stream pulls pages at its own pace; a session without one takes them as they are made
    final void feed_output(SendHandler producer)
    {
        _producer = producer;
        _crlf = CrlfFilter(producer);
        if (Stream s = _stream)
        {
            s.tx_handler(&provide_output_page);
            return;
        }
        pull_output();
    }

    // abandons the output the stream has not yet pulled; text written meanwhile still goes
    final void release_output(SendHandler producer)
    {
        if (_producer && _producer !is producer)
            return;
        _producer = null;
        page_unwait(&_output_waiter);
        cancel_output_continuation();
        if (Stream s = _stream)
        {
            if (_text && _stream_subscribed)
                s.tx_handler(&provide_output_page);
            else
                s.release_tx_handler(&provide_output_page);
        }
    }

    // output is still being made, or waits for the stream or the line
    final bool output_busy() const
        => _text !is null || _producer !is null || _output_continuing || (_stream && _stream.tx_queued() != 0);

    version (cli)
    {
        final bool show_prompt(bool show)
        {
            bool old = _show_prompt.swap(show);
            if (show && !old)
                poll_terminal_events();
            if ((_features & ClientFeatures.escape) && !_current_command)
            {
                if (show && !old)
                    send_prompt_and_buffer(true);
                else if (!show && old)
                    clear_line();
            }
            return old;
        }

        final const(char)[] set_prompt(const(char)[] prompt)
        {
            const(char)[] old = _prompt_suffix.swap(prompt);
            if (prompt[] != old[])
                rebuild_prompt();
            return old;
        }
    }

    package final void set_scope(Scope* s)
    {
        if (_cur_scope is s)
            return;
        _cur_scope = s;
        version (cli)
            rebuild_prompt();
    }

    version (cli)
    {
        final ptrdiff_t read_input(char[] buffer)
        {
            import urt.util : min;

            size_t n = min(buffer.length, _buffer.length);
            if (n == 0)
                return 0;
            buffer[0 .. n] = _buffer[0 .. n];
            _buffer.erase(0, n);
            _position = cast(uint)min(_position, _buffer.length);
            return cast(ptrdiff_t)n;
        }

        final const(char)[] get_input()
            => _buffer[];

        final void feed_input(const(char)[] text)
        {
            receive_input(text);
        }

        final void feed_input(Array!char text)
        {
            receive_input(text[]);
        }

        final ptrdiff_t append_input(const(char)[] text)
        {
            assert(_console != null, "Session was closed!");
            assert(!_current_command);

            assert(_buffer.length + text.length <= MaxStringLen, "Exceeds max string length");
            _buffer.reserve(cast(ushort)(_buffer.length + text.length));

            MutableString!0 before = _buffer;
            uint before_pos = _position;

            const(char)* t = text.ptr;
            size_t len = text.length;
            size_t i = 0;
            while (i < len)
            {
                size_t take = 1;

                if (t[i] == '\x7f')
                    goto erase_char;
                if (size_t ansiLen = parse_ansi_code(t[i .. len]))
                {
                    take = ansiLen;
                    handle_ansi_sequence(t[i .. i + ansiLen]);
                }
                else if (t[i] < '\x20')
                {
                    if (t[i] == '\x03')
                    {
                        i += 1;
                        goto close_session;
                    }
                    else if (t[i] == '\n')
                    {
                        len = i;
                        break;
                    }
                    else if (t[i] == '\r')
                    {
                        // Normalize: consume \n or \0 (NVT stuffing) after \r
                        if (i + 1 < len && (t[i + 1] == '\n' || (_nvt_input && t[i + 1] == '\0')))
                            ++i;
                        len = i;
                        break;
                    }
                    else if (t[i] == '\b')
                    {
                    erase_char:
                        if (_position > 0)
                            _buffer.erase(--_position, 1);
                    }
                    else if (t[i] == '\x17') // Ctrl+W / Ctrl+Backspace
                    {
                        uint start = word_boundary_left();
                        if (_position > start)
                        {
                            _buffer.erase(start, _position - start);
                            _position = start;
                        }
                    }
                    else if (t[i] == '\t')
                    {
                        handle_tab_completion();
                        if (_suggestion_pending)
                        {
                            i += take;
                            continue;
                        }
                    }
                    else if (t[i] == '\x15') // Ctrl+U - kill line
                    {
                        _buffer.clear();
                        _position = 0;
                    }
                    else if (t[i] == '\a')
                        do_bell();
                }
                else
                {
                    _buffer.insert(_position, t[i .. i + take]);
                    _position += take;
                }

                i += take;
                _suggestion_pending = false;
            }

            echo_diff(before[], before_pos);

            return len;

        close_session:
            close_session();
            _buffer = text[i .. $];
            return -1;
        }

        final MutableString!0 take_input()
        {
            MutableString!0 take = _buffer.move;
            _buffer = null;
            _position = 0;
            return take.move;
        }
    }


    final ushort width() => _width;
    final ushort height() => _height;
    final ClientFeatures features() => _features;

    version (cli)
    {
        final void set_features(ClientFeatures f, ushort w = 0, ushort h = 0)
        {
            _features = f;
            _features_override = true;
            if (w) _width = w;
            if (h) _height = h;
        }

        final Array!String suggest(const(char)[] text)
            => _console.suggest(text, _cur_scope);
    }

    final void set_local(const(char)[] name, ref const Variant value)
    {
        _session_locals[make_string(name)] = value;
    }

protected:
    // a session without a stream takes the pages as they are made, a turn at a time, and waits for one when none is free
    void pull_output()
    {
        TxRequest req = TxRequest(max_tx_page, getTime() + tx_slice);
        while (true)
        {
            uint generation = page_free_generation();
            TxStatus status;
            Page* page = provide_output_page(req, status);
            if (page)
            {
                write_output(cast(const(char)[])page.data, false);
                page_free(page);
            }
            if (status == TxStatus.starved)
            {
                _output_waiter.wake = &pull_output;
                if (page_wait(&_output_waiter, generation))
                    return;
                continue;
            }
            if (status != TxStatus.more && status != TxStatus.yield)
                return;
            if (status == TxStatus.yield || getTime() >= req.deadline)
            {
                _output_continuing = true;
                g_app.schedule(getTime(), &continue_output);
                return;
            }
        }
    }

    version (cli)
    {
        final void enter_command(const(char)[])
        {
            if (_features & ClientFeatures.escape)
                write_output("", true);
        }

        final void command_finished(CommandState, CommandCompletionState)
        {
            if (_show_prompt && (_features & ClientFeatures.escape))
                write_output(_prompt[], false);
        }

        final void show_suggestions(const(String)[] suggestions)
        {
            if (_features & ClientFeatures.escape)
                write_output("", true);

            size_t max = 0;
            foreach (ref s; suggestions)
                max = max < s.length ? s.length : max;

            MutableString!0 text;
            size_t line_offset = 0;
            foreach (ref s; suggestions)
            {
                if (line_offset + max + 3 > _width)
                {
                    text ~= "\n";
                    line_offset = 0;
                }
                text.append_format("   {0, *1}", s[], max);
                line_offset += max + 3;
            }

            write_line(text);

            if (_show_prompt && (_features & ClientFeatures.escape))
                send_prompt_and_buffer(false);
        }

        final void receive_input(const(char)[] input)
        {
            if (_current_command)
            {
                import urt.string : findFirst;
                size_t ctrl_c = input.findFirst('\x03');
                if (ctrl_c < input.length)
                {
                    _current_command.request_cancel();
                    _buffer.clear();
                    _position = 0;
                    _buffer ~= input[ctrl_c + 1 .. $];
                }
                else
                    _buffer ~= input;
                return;
            }

            MutableString!0 input_backup;
            while (!_current_command && !input.empty)
            {
                ptrdiff_t taken = append_input(input);

                if (taken < 0)
                {
                    // session was termianted...
                    return;
                }
                else if (taken < input.length)
                {
                    import manager.expression : skip_whitespace_and_newlines;
                    MutableString!0 cmdInput = take_input();
                    const(char)[] command = cmdInput[];
                    skip_whitespace_and_newlines(command);
                    _buffer = input[taken + 1 .. $];

                    Variant result;
                    if (command.empty || execute(command, result))
                    {
                        // possible the command terminated the session
                        if (!is_attached())
                            return;

                        // command was instantaneous; take leftover input and continue
                        input_backup = take_input();
                        input = input_backup[];
                    }
                }
                else
                    break;
            }
        }

        public final void load_history(const char[] filename)
        {
            // TODO: probably should store a history file per user... (pending user login?)

            Result result = open(_history_file, filename, FileOpenMode.ReadWrite);
            if (result.failed)
            {
                writeError("Error opening history:", result.file_result);
                return;
            }

            ulong size = _history_file.get_size();

            // TODO: maybe we should specify a "MAX_ALLOC" or something...
            assert(size <= size_t.max, "File too large to read into memory");
            size_t file_size = cast(size_t)size;

            char[] mem = cast(char[])alloc(file_size);
            if (mem == null)
            {
                writeError("Error allocating memory for history");
                return;
            }

            scope(exit)
                free(mem);

            _history_file.read(mem, file_size);

            char[] buff = mem.trim;
            while (!buff.empty)
            {
                // take the next line
                const(char)[] line = buff.split!('\n', false);
                if (!line.empty)
                {
                    _history ~= MutableString!0(line);
                    trim_history();
                }
            }
            _history_cursor = cast(uint)_history.length;
        }

        final void close_history()
        {
            if (_history_file.is_open())
                _history_file.close();
        }

        final void add_to_history(const(char)[] line)
        {
            if (!line.empty && (_history.empty || line[] != _history[$-1][]))
            {
                _history.pushBack(MutableString!0(line));
                trim_history();

                if (_history_file.is_open)
                {
                    static bool write_to_file(char[] text, ref File file)
                    {
                        size_t bytes_written;
                        Result result = file.write(text, bytes_written);
                        if (result.succeeded && bytes_written == text.length)
                            return true;

                        writeError("Error writing session history.");
                        return false;
                    }

                    _history_file.set_pos(0);
                    size_t total_size;
                    bool success = true;
                    foreach (entry; _history)
                    {
                        success = write_to_file(entry[], _history_file);
                        if (!success)
                            break;

                        total_size += entry.length;

                        success = write_to_file(cast(char[])"\n", _history_file);
                        if (!success)
                            break;

                        total_size += 1;
                    }

                    if (success)
                        _history_file.set_size(total_size);
                    else
                        _history_file.close();
                }
            }
            _history_cursor = cast(uint)_history.length;
        }

        final void do_bell()
        {
        }

        final bool execute(const(char)[] command, out Variant result)
        {
            add_to_history(command);
            _history_head.clear();

            enter_command(command);

            _current_command = _console.execute(this, command, result);

            if (!is_attached())
            {
                assert(_current_command is null);
                return true;
            }

            if (!_current_command)
            {
                echo_result(result);
                command_finished(null, CommandCompletionState.finished);
            }
            return _current_command is null;
        }
    }

    final void echo_result(ref const Variant result)
    {
        if (result.isNull)
            return;
        ptrdiff_t l = result.toString(null, null, null);
        if (l <= 0)
            return;
        Array!char buffer;
        l = result.toString(buffer.extend(l), null, null);
        write_line(buffer[0..l]);
    }

private:
    final void write_packed_line(const(void)* packed, size_t mask)
    {
        import urt.mem.temp : tconcat_impl;
        write_output(tconcat_impl(packed, mask), true);
    }

    ObjectRef!Stream _stream;
    version (cli)
    {
        String _history_path;
        String _initial_command;
    }

    ClientFeatures _features;
    ushort _width = 80;
    ushort _height = 24;
    version (cli)
        TerminalProfile _profile;

    version (cli)
    {
        bool _show_prompt = false;
        bool _suggestion_pending = false;
    }
    bool _started = false;
    bool _closing = false;
    bool _close_requested = false;
    bool _destroy_requested = false;
    version (cli)
        bool _nvt_input = false;
    bool _stream_subscribed = false;
    version (cli)
    {
        bool _features_override = false;
        bool _profile_set = false;
    }
    bool _output_continuing;    // a stream-less pull resumes on the next loop pass

    version (cli)
    {
        const(char)[] _prompt_suffix;
        MutableString!0 _prompt;
        MutableString!0 _buffer;
        uint _position = 0;
    }
    else
    {
        MutableString!0 _line;
        MutableString!0 _input;     // arrived while a command ran; taken when it finishes
        bool _discarding;
    }

    CommandState _current_command = null;
    SendHandler _producer;
    CrlfFilter _crlf;
    PageWaiter _output_waiter;
    Page* _text;            // written output the stream has not yet pulled, packed
    uint _lost_lines;       // writes dropped since the last one that went; the next says so

    enum size_t held_limit = 8 * 1024;

    // a write is held whole or not at all; one that is not is counted and the next one that goes says so
    final bool commit(const(char)[] text, bool newline, bool raw = false)
    {
        if (!enqueue(text, newline, raw))
        {
            ++_lost_lines;
            return false;
        }
        arm_output();
        return true;
    }

    // the write as the client sees it, behind the marker for what was lost before it, or the chain as it was
    final bool enqueue(const(char)[] text, bool newline, bool raw)
    {
        immutable bool crlf = (_features & ClientFeatures.crlf) != 0;
        const(char)[] mark;
        if (_lost_lines)
        {
            import urt.string.format : tconcat;
            mark = tconcat("[session: ", _lost_lines, " lines lost]\r\n");
        }
        size_t bytes = mark.length + text.length + (newline ? 1 + crlf : 0);
        if (crlf && !raw)
            bytes += bare_newlines(text);
        if (chain_bytes(_text) + bytes > held_limit)
            return false;
        TxWriter writer = TxWriter(_text, bytes);
        if (!writer)
            return false;
        writer.put(mark);
        if (crlf && !raw)
            put_lines(writer, text);
        else
            writer.put(text);
        if (newline)
            writer.put(crlf ? "\r\n" : "\n");
        _lost_lines = 0;
        return true;
    }

    static size_t bare_newlines(const(char)[] text)
    {
        size_t count;
        foreach (i, c; text)
            if (c == '\n' && (i == 0 || text[i - 1] != '\r'))
                ++count;
        return count;
    }

    // bare \n becomes \r\n for NVT clients
    static void put_lines(ref TxWriter writer, const(char)[] text)
    {
        size_t written;
        foreach (i, c; text)
        {
            if (c == '\n' && (i == 0 || text[i - 1] != '\r'))
            {
                writer.put(text[written .. i]);
                writer.put("\r\n");
                written = i + 1;
            }
        }
        writer.put(text[written .. $]);
    }

    // output reaches the stream only while this session is subscribed to it
    final void arm_output()
    {
        if (Stream s = _stream)
        {
            if (_stream_subscribed)
                s.tx_handler(&provide_output_page);
        }
        else
            pull_output();
    }

    version (cli)
    {
        Array!(MutableString!0) _history;
        uint _history_cursor = 0;
        MutableString!0 _history_head;
        File _history_file;
    }

    void stream_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.online)
            return;
        unsubscribe_stream();
        if (_stream && (_stream.flags & ObjectFlags.temporary))
            _stream = null;
        restart();
    }

    void unsubscribe_stream()
    {
        if (_stream_subscribed)
        {
            _stream.release_rx_handler(&stream_rx);
            if (Stream s = _stream)
                s.release_tx_handler(&provide_output_page);
            _stream.unsubscribe(&stream_state_change);
            _stream_subscribed = false;
            // nothing pulls what is made, so the output is abandoned
            _producer = null;
            free_tx_chain(_text);
            _text = null;
            _lost_lines = 0;
        }
    }

    version (cli)
    {
        void stream_rx(Stream, const(void)[] data, MonoTime)
        {
            const(char)[] text = cast(const(char)[])data;
            if (_current_command && _current_command.consumes_input())
                _current_command.receive_input(text);
            else
                receive_input(text);
        }
    }
    else
    {
        // without the cli a terminal runs each line as it arrives: echoed, never edited
        void stream_rx(Stream, const(void)[] data, MonoTime)
        {
            const(char)[] text = cast(const(char)[])data;
            if (_current_command)
            {
                if (_current_command.consumes_input())
                {
                    _current_command.receive_input(text);
                    return;
                }
                size_t ctrl_c = text.findFirst('\x03');
                if (ctrl_c < text.length)
                {
                    interrupt();
                    text = text[ctrl_c + 1 .. $];
                }
                queue_input(text);
                return;
            }
            queue_input(text);
            run_input();
        }

        // input that overflows is dropped up to a line break, so no command runs cut short or joined to another
        void queue_input(const(char)[] text)
        {
            if (_input.length + text.length <= MaxStringLen)
            {
                _input ~= text;
                return;
            }
            write_output("input overflow: dropped up to the next line", true);
            _input.clear();
            _line.clear();
            size_t last = text.length;
            while (last > 0 && text[last - 1] != '\r' && text[last - 1] != '\n')
                --last;
            _discarding = last == 0 || text.length - last > MaxStringLen;
            if (!_discarding)
                _input ~= text[last .. $];
        }

        // Ctrl-C cancels the running command, and what follows it starts afresh
        void interrupt()
        {
            _current_command.request_cancel();
            _input.clear();
            _line.clear();
            _discarding = false;
        }

        void take_terminal(TerminalChannel* term)
        {
            _features = term.features;
            _width = cast(ushort)term.width;
            _height = cast(ushort)term.height;
        }

        void run_input()
        {
            MutableString!0 echo;
            size_t i = 0;
            while (i < _input.length && !_current_command)
            {
                char c = _input[i++];
                if (echo.length >= 512)
                {
                    write_output(echo[], false);
                    echo.clear();
                }
                if (_discarding)
                {
                    _discarding = c != '\r' && c != '\n';
                    continue;
                }
                if (c == '\r' || c == '\n')
                {
                    if (_line.empty)
                        continue;
                    echo ~= '\n';
                    write_output(echo[], false);
                    echo.clear();
                    MutableString!0 line = _line.move;
                    _line = null;
                    Variant result;
                    _current_command = _console.execute(this, line[], result);
                    if (!_current_command)
                        echo_result(result);
                    if (!is_attached())
                        return;
                }
                else if (c == '\b' || c == '\x7f')
                {
                    if (_line.empty)
                        continue;
                    _line.erase(_line.length - 1, 1);
                    echo ~= "\b \b";
                }
                else if (c >= ' ')
                {
                    if (_line.length == MaxStringLen)
                    {
                        echo ~= '\n';
                        write_output(echo[], false);
                        echo.clear();
                        write_output("line too long: dropped", true);
                        _line.clear();
                        _discarding = true;
                        continue;
                    }
                    _line ~= c;
                    echo ~= c;
                }
            }
            _input.erase(0, i);
            if (echo.length)
                write_output(echo[], false);
            if (_current_command)
            {
                size_t ctrl_c = _input[].findFirst('\x03');
                if (ctrl_c < _input.length)
                {
                    MutableString!0 rest = _input[ctrl_c + 1 .. $];
                    interrupt();
                    _input = rest.move;
                }
            }
        }
    }

    // held text first, then the producer; starved while held text waits for a page
    Page* provide_output_page(ref const TxRequest req, out TxStatus status)
    {
        if (_text)
            return take_tx_page(_text, req, status);
        if (!_producer)
        {
            status = TxStatus.idle;
            return null;
        }
        Page* page = (_features & ClientFeatures.crlf) ? _crlf.produce(req, status) : _producer(req, status);
        if (status != TxStatus.more && status != TxStatus.yield && status != TxStatus.starved)
            _producer = null;
        return page;
    }

    void continue_output(MonoTime)
    {
        _output_continuing = false;
        pull_output();
    }

    void cancel_output_continuation()
    {
        if (!_output_continuing)
            return;
        _output_continuing = false;
        g_app.cancel(&continue_output);
    }

    void finish_close()
    {
        _close_requested = true;
        // a configured session has no client to hand back to, so it re-offers a prompt
        if (_flags & (ObjectFlags.dynamic | ObjectFlags.temporary))
            request_destroy();
        else
            restart();
    }

    version (cli)
    {
        void poll_terminal_events()
        {
            if (!_stream)
                return;
            auto term = _stream.terminal_channel();
            if (!term)
                return;
            if (term.pending_events & TerminalEvents.resized)
            {
                _width = cast(ushort)term.width;
                _height = cast(ushort)term.height;
                term.pending_events &= ~TerminalEvents.resized;
            }
            if (term.pending_events & TerminalEvents.features_changed)
            {
                if (!_features_override)
                    _features = term.features;
                term.pending_events &= ~TerminalEvents.features_changed;
                if (_show_prompt && (_features & ClientFeatures.escape))
                    send_prompt_and_buffer(true);
            }
            if (term.pending_events & TerminalEvents.interrupt)
            {
                term.pending_events &= ~TerminalEvents.interrupt;
                char[1] ctrl_c = ['\x03'];
                if (_current_command && _current_command.consumes_input())
                    _current_command.receive_input(ctrl_c[]);
                else
                    receive_input(ctrl_c[]);
            }
        }

        import urt.string.ascii : is_alpha_numeric, is_whitespace;

        static bool is_word_char(char c)
            => is_alpha_numeric(c) || c == '_' || c == '-';

        // TODO: this skipping logic is not great
        uint word_boundary_right()
        {
            uint p = _position;
            uint len = cast(uint)_buffer.length;
            while (p < len && is_whitespace(_buffer[p]))
                ++p;
            while (p < len && is_word_char(_buffer[p]))
                ++p;
            while (p < len && !is_word_char(_buffer[p]) && !is_whitespace(_buffer[p]))
                ++p;
            while (p < len && is_whitespace(_buffer[p]))
                ++p;
            return p;
        }

        // TODO: this skipping logic is not great
        uint word_boundary_left()
        {
            uint p = _position;
            while (p > 0 && is_whitespace(_buffer[p - 1]))
                --p;
            while (p > 0 && !is_word_char(_buffer[p - 1]) && !is_whitespace(_buffer[p - 1]))
                --p;
            while (p > 0 && is_word_char(_buffer[p - 1]))
                --p;
            while (p > 0 && is_whitespace(_buffer[p - 1]))
                --p;
            return p;
        }

        void handle_ansi_sequence(const(char)[] seq)
        {
            if (seq[] == ANSI_DEL)
            {
                if (_position < _buffer.length)
                    _buffer.erase(_position, 1);
            }
            else if (seq[] == ANSI_ARROW_UP)
                history_prev();
            else if (seq[] == ANSI_ARROW_DOWN)
                history_next();
            else if (seq[] == ANSI_ARROW_LEFT)
            {
                if (_position > 0)
                    --_position;
            }
            else if (seq[] == ANSI_ARROW_RIGHT)
            {
                if (_position < _buffer.length)
                    ++_position;
            }
            else if (seq[] == "\x1b[1;5D" || seq[] == "\x1bOD") // Ctrl+Left
                _position = word_boundary_left();
            else if (seq[] == "\x1b[1;5C" || seq[] == "\x1bOC") // Ctrl+Right
                _position = word_boundary_right();
            else if (seq[] == "\x1b[3;5~") // Ctrl+Delete
            {
                uint end = word_boundary_right();
                if (end > _position)
                    _buffer.erase(_position, end - _position);
            }
            else if (seq[] == ANSI_HOME1 || seq[] == ANSI_HOME2 || seq[] == ANSI_HOME3)
                _position = 0;
            else if (seq[] == ANSI_END1 || seq[] == ANSI_END2 || seq[] == ANSI_END3)
                _position = cast(uint)_buffer.length;
        }

        void history_prev()
        {
            if (_history_cursor > 0)
            {
                if (_history_cursor == _history.length)
                    _history_head = _buffer.move;
                --_history_cursor;
                _buffer = _history[_history_cursor][];
                _position = cast(uint)_buffer.length;
            }
        }

        void history_next()
        {
            if (_history_cursor < _history.length)
            {
                ++_history_cursor;
                if (_history_cursor != _history.length)
                    _buffer = _history[_history_cursor];
                else
                {
                    _buffer = _history_head.move;
                    _history_head.clear();
                }
                _position = cast(uint)_buffer.length;
            }
        }

        ReclaimResult reclaim_history(size_t bytes_needed, out bool reclaimed)
        {
            reclaimed = false;
            if (!bytes_needed)
                return ReclaimResult.exhausted;
            foreach (i, ref entry; _history[])
            {
                if (!entry.ptr || entry.capacity + 4 < bytes_needed)
                    continue;
                size_t count = i + 1;
                _history.remove(0, count);
                _history_cursor = _history_cursor >= count ? _history_cursor - cast(uint)count : 0;
                reclaimed = true;
                return ReclaimResult.more;
            }

            bool satisfied = _history.ptr && _history.capacity * MutableString!0.sizeof >= bytes_needed;
            // Moving into locals is the back door to free the backing allocations on scope exit.
            Array!(MutableString!0) history = _history.move;
            reclaimed = history.ptr !is null;
            _history_cursor = 0;
            if (satisfied)
                return _history_head.ptr ? ReclaimResult.more : ReclaimResult.exhausted;

            MutableString!0 head = _history_head.move;
            reclaimed |= head.ptr !is null;
            return ReclaimResult.exhausted;
        }

        bool has_reclaimable_history() const pure
            => _history.ptr !is null || _history_head.ptr !is null;

        void trim_history()
        {
            while (_history.length > max_history_entries)
            {
                _history.popFront();
                if (_history_cursor > 0)
                    --_history_cursor;
            }
        }

        void handle_tab_completion()
        {
            if (_suggestion_pending)
            {
                Array!String suggestions = _console.suggest(_buffer[], _cur_scope);
                if (!suggestions.empty)
                    show_suggestions(suggestions[]);
                _suggestion_pending = false;
            }
            else
            {
                const(char)[] completeFrom = _buffer[0 .. _position];
                MutableString!0 completed = _console.complete(completeFrom, _cur_scope);
                if (completed[] != completeFrom[])
                {
                    uint oldPos = _position;
                    _position = cast(uint)completed.length;
                    completed ~= _buffer[oldPos .. $];
                    _buffer = completed.move;
                }
                else
                    _suggestion_pending = true;
            }
        }

        void echo_diff(const(char)[] before, uint before_pos)
        {
            import urt.util : min;

            if (!(_features & ClientFeatures.escape))
                return;

            size_t diff_offset = 0;
            size_t dlen = min(_buffer.length, before.length);
            while (diff_offset < dlen && before[diff_offset] == _buffer[diff_offset])
                ++diff_offset;
            bool no_change = _buffer.length == before.length && diff_offset == _buffer.length;

            MutableString!0 echo;
            if (no_change)
            {
                if (before_pos != _position)
                {
                    if (_position < before_pos)
                        echo.concat("\x1b[", before_pos - _position, 'D');
                    else
                        echo.concat("\x1b[", _position - before_pos, 'C');
                }
            }
            else
            {
                if (diff_offset != before_pos)
                {
                    if (diff_offset < before_pos)
                        echo.concat("\x1b[", before_pos - diff_offset, 'D');
                    else
                        echo.concat("\x1b[", diff_offset - before_pos, 'C');
                }

                if (diff_offset < _buffer.length)
                    echo.append(_buffer[diff_offset .. $]);

                if (_buffer.length < before.length)
                    echo.append("\x1b[K");

                if (echo.length && _position != _buffer.length)
                {
                    assert(_position < _buffer.length);
                    echo.append("\x1b[", _buffer.length - _position, 'D');
                }
            }

            if (echo.length)
                write_output(echo[], false);
        }

        void clear_line()
        {
            write_output("\r\x1b[K", false);
        }

        void send_prompt_and_buffer(bool with_clear = false)
        {
            import urt.string.format;

            if (_features & ClientFeatures.escape)
            {
                char[] prompt = tformat("{0, ?1}{2}{3}\x1b[K{@5, ?4}", "\r", with_clear, _prompt[], _buffer, _position < _buffer.length, "\x1b[{6}D", _buffer.length - _position);
                write_output(prompt, false);
            }
            else
            {
                if (with_clear)
                    write_output("\r", false);
                char[] prompt = tformat("{0}{1}", _prompt[], _buffer);
                write_output(prompt, false);
            }
        }

        void rebuild_prompt()
        {
            MutableString!0 buf;
            buf ~= '[';
            append_scope_path(buf, _cur_scope);
            buf ~= ']';
            buf ~= _prompt_suffix;

            if (buf[] == _prompt[])
                return;
            _prompt = buf.move;

            if ((_features & ClientFeatures.escape) && !_current_command && _executing_context is null && _show_prompt)
                send_prompt_and_buffer(true);
        }

        void append_scope_path(ref MutableString!0 buf, Scope* s)
        {
            if (s is null || s.parent(*_console) is null)
            {
                buf ~= '/';
                return;
            }
            walk_scope_path(buf, s);
        }

        void walk_scope_path(ref MutableString!0 buf, Scope* s)
        {
            Scope* p = s.parent(*_console);
            if (p is null)
                return;
            walk_scope_path(buf, p);
            buf ~= '/';
            buf ~= s.name[];
        }
    }

package:
    Console* _console;
    Scope* _cur_scope = null;
    Context _executing_context = null;
    Map!(String, Variant) _session_locals;
    Variant _return_value;
    bool _returning = false;

    final ref CommandState current_command() => _current_command;
}

// a session its owner pulls: text written to it is held in pages, and output fed to it waits for the owner's pull
final class ProducerSession : Session
{
nothrow @nogc:

    ~this()
    {
        release();
    }

    this(CID id, ObjectFlags flags, ref Console console)
    {
        super(id, flags, console);
    }

    // called on the loop pass after output becomes waiting
    void delegate() nothrow @nogc ready;

    // idle while nothing waits, though the command may make more
    Page* produce(ref const TxRequest req, out TxStatus status)
    {
        Page* page = provide_output_page(req, status);
        if (status == TxStatus.end || status == TxStatus.abort)
            status = page ? TxStatus.more : TxStatus.idle;
        return page;
    }

    bool idle() const
        => !output_busy;

    void release()
    {
        if (_waking)
            g_app.cancel(&wake);
        _waking = false;
        ready = null;
        free_tx_chain(_text);
        _text = null;
    }

    override bool write_output(const(char)[] text, bool newline)
        => commit(text, newline);

protected:
    override void pull_output()
    {
        announce();
    }

private:
    bool _waking;

    void announce()
    {
        if (_waking || !ready)
            return;
        _waking = true;
        g_app.schedule(getTime(), &wake);
    }

    void wake(MonoTime)
    {
        _waking = false;
        if (ready)
            ready();
    }
}

final class StringSession : Session
{
nothrow @nogc:

    ~this() {}

    this(CID id, ObjectFlags flags, ref Console console)
    {
        super(id, flags, console);
    }

    const(char[]) getOutput() const pure
    {
        return _output[];
    }

    MutableString!0 takeOutput()
    {
        return _output.move;
    }

    void clearOutput()
    {
        _output = null;
    }

    override bool write_output(const(char)[] text, bool newline)
    {
        if (newline)
            _output.append(text, '\n');
        else
            _output ~= text;
        return true;
    }

private:
    MutableString!0 _output;
}


struct ConsoleSessionModule
{
    mixin DeclareStaticModule!"console.session";
nothrow @nogc:

    version (cli)
    {
        static void init()
        {
            g_app.register_enum!TerminalProfile();
            g_app.console.register_collection!Session();

            bool registered = register_reclaimer(&reclaim_history, 180, false);
            debug assert(registered, "console history reclaimer registration failed");
        }

        static void deinit()
        {
            unregister_reclaimer(&reclaim_history);
        }
    }

    static void update()
    {
        Collection!Session().update_all();
    }

private:
    version (cli)
    static ReclaimResult reclaim_history(size_t bytes_needed)
    {
        foreach (session; Collection!Session().values)
        {
            bool reclaimed;
            ReclaimResult result = session.reclaim_history(bytes_needed, reclaimed);
            if (!reclaimed)
                continue;
            if (result == ReclaimResult.more)
                return result;
            foreach (remaining; Collection!Session().values)
                if (remaining.has_reclaimable_history())
                    return ReclaimResult.more;
            return ReclaimResult.exhausted;
        }
        return ReclaimResult.exhausted;
    }
}


version (cli) {} else
unittest
{
    Console* console = alloc!Console(null, StringLit!"test.plain-session");
    auto sessions = Collection!Session();
    Session session = alloc!Session(sessions.allocate_id("plain-session-test"), ObjectFlags.dynamic, *console);
    sessions.add(session);
    session.do_update();

    session._input = ":put a\n:put b";
    session.run_input();
    assert(session._input.empty && session._line[] == ":put b", "a complete line runs and the partial one waits");

    char[MaxStringLen] big = 'x';
    session.queue_input("1");
    session.queue_input(big[]);
    assert(session._input.empty && session._line.empty && session._discarding, "an overflow drops the partial line it would have cut");
    session.queue_input("y\n:put c");
    session.run_input();
    assert(!session._discarding && session._line[] == ":put c", "discarding ends at the next line break");

    session._line.clear();
    session._input = big[];
    session.run_input();
    assert(session._line.length == MaxStringLen);
    session._input = "zz\n:put d";
    session.run_input();
    assert(session._line[] == ":put d", "a line past the limit is dropped whole, never run");

    session.destroy();
    sessions.update_all();
}


version (unittest):
version (cli):

private final class SessionTestStream : Stream
{
nothrow @nogc:

    ~this() {}

    enum type_name = "session-test-stream";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!SessionTestStream, id, flags);
    }

    override ptrdiff_t transmit(const(void)[] data)
    {
        _output ~= cast(const(ubyte)[])data;
        return data.length;
    }

    override size_t tx_request() const
        => _output.length < limit ? limit - _output.length : 0;

    const(ubyte)[] output() const pure
        => _output[];

    size_t limit = size_t.max;

private:
    Array!ubyte _output;
}


unittest
{
    import urt.mem;

    Console* console = alloc!Console(null, StringLit!"test.session");

    SessionTestStream stream = Collection!SessionTestStream().create("session-test-stream");
    assert(stream && stream.running);

    auto sessions = Collection!Session();
    CID id = sessions.allocate_id("configured-session-test");
    Session session = alloc!Session(id, ObjectFlags.none, *console);
    session.stream(stream);
    session.profile(TerminalProfile.dumb);
    session.initial_command(StringLit!":put started");
    sessions.add(session);
    session.do_update();

    assert(session.running);
    assert(session.attached());
    assert(cast(const(char)[])stream.output == "started\r\n");

    session.add_to_history("one");
    session.add_to_history("two");
    session.add_to_history("three");
    session.history_prev();
    assert(session._buffer[] == "three");
    bool reclaimed;
    assert(session.reclaim_history(size_t.max, reclaimed) == ReclaimResult.exhausted && reclaimed);
    assert(session._history.empty);
    assert(session._history_cursor == 0);

    // type-ahead is echoed once, as the line editor takes it, not again with each prompt
    {
        session.set_features(terminal_features(TerminalProfile.xterm));
        session.show_prompt(true);
        size_t before = stream.output.length;
        session.feed_input(":put 1\n:put 2\n:put 3\n:put 4\n");
        const(char)[] text = cast(const(char)[])stream.output[before .. $];
        size_t echoes;
        for (size_t i = 0; i + 4 <= text.length; ++i)
            echoes += text[i .. i + 4] == ":put";
        assert(echoes == 4);
        session.show_prompt(false);
        session.set_features(terminal_features(TerminalProfile.dumb));
    }

    // output that has ended can still be abandoned, with the part the stream has not taken
    {
        static struct Burst
        {
        nothrow @nogc:
            size_t produce(char[] buffer, MonoTime, out TxStatus status)
            {
                buffer[0 .. 300] = 'x';
                status = TxStatus.end;
                return 300;
            }
        }
        Burst burst;
        FillProducer feed = FillProducer(&burst.produce, max_tx_page);
        size_t before = stream.output.length;
        stream.limit = before + 200;
        session.feed_output(&feed.produce);
        assert(stream.output.length > before && stream.output.length < before + 300 && session.output_busy, "the tail waits for the stream");
        session.release_output(&feed.produce);
        feed.release();
        assert(!session.output_busy);
        stream.limit = size_t.max;
    }

    // writes past the held cap are lost, and the first one that goes again says how many
    {
        size_t before = stream.output.length;
        stream.limit = before;
        char[100] fill = 'z';
        foreach (i; 0 .. 100)
            session.write_line(fill[]);
        assert(chain_bytes(session._text) <= Session.held_limit && session._lost_lines > 0, "the cap holds");
        stream.limit = size_t.max;
        session.write_line("end");
        assert(chain_bytes(session._text) == 0 && session._lost_lines == 0);
        import urt.string : contains;
        const(char)[] text = cast(const(char)[])stream.output[before .. $];
        assert(text.contains("[session: ") && text.contains(" lines lost]") && text[$ - 5 .. $] == "end\r\n", "the marker precedes the next write");
    }

    // the cap is on what the client receives: bare newlines count twice for a CRLF client
    {
        size_t before = stream.output.length;
        stream.limit = before;
        char[4096] bare = '\n';
        assert(session.write_output(bare[], false) && chain_bytes(session._text) == 8192, "4096 bare newlines are 8192 bytes held");
        assert(!session.write_output("x", false) && chain_bytes(session._text) == 8192 && session._lost_lines == 1, "a write that does not fit leaves the chain as it was");
        stream.limit = size_t.max;
        stream.tx_handler(&session.provide_output_page);
        assert(chain_bytes(session._text) == 0, "the line pulls the held text when it has room");
        session.write_line("end");
        import urt.string : contains;
        const(char)[] text = cast(const(char)[])stream.output[before .. $];
        assert(session._lost_lines == 0 && text.contains("[session: 1 lines lost]") && text[$ - 5 .. $] == "end\r\n");
    }

    // an offered record waits while a page is held for the stream, and is not counted as lost
    {
        stream.limit = stream.output.length;
        char[400] record = 'r';
        size_t offered;
        while (session.offer_output(record[], true))
            ++offered;
        assert(offered == 4 && chain_bytes(session._text) >= max_tx_page && session._lost_lines == 0, "the follower runs one page ahead");
        stream.limit = size_t.max;
        stream.tx_handler(&session.provide_output_page);
        assert(chain_bytes(session._text) == 0 && session.offer_output(record[], true));
        stream.tx_handler(&session.provide_output_page);
    }

    // a print the stream takes whole completes on its first update; one it cannot take waits for the line
    {
        import manager.console.table : print_table, Table;

        Table small;
        small.add_column("name");
        small.add_row();
        small.cell("one");
        CommandState print = print_table(session, small);
        assert(print.update() == CommandCompletionState.finished, "output the stream takes at once completes at once");
        free(print);

        Table large;
        large.add_column("name");
        foreach (i; 0 .. 200)
        {
            large.add_row();
            large.cell("a row of some length");
        }
        stream.limit = stream.output.length + 1000;
        print = print_table(session, large);
        assert(print.update() == CommandCompletionState.in_progress);
        print.request_cancel();
        assert(print.update() == CommandCompletionState.finished);
        free(print);
        stream.limit = size_t.max;
    }

    // written text waits packed in one chain and is produced in order, in the pieces the requests allow
    {
        CID producer_id = sessions.allocate_id("producer-session-test");
        ProducerSession producer = alloc!ProducerSession(producer_id, ObjectFlags.dynamic, *console);
        producer.write_output("first", true);
        producer.write_output("second", true);
        assert(producer._text && !producer._text.next && !producer.idle, "writes pack into one page");
        producer.shutdown();
        assert(producer._text, "held output outlives the session's shutdown until it is produced");
        TxStatus status;
        Array!char got;
        while (Page* page = producer.produce(TxRequest(4), status))
        {
            got ~= cast(const(char)[])page.data;
            page_free(page);
        }
        assert(got[] == "first\nsecond\n" && status == TxStatus.idle && producer.idle);
        producer.release();
        free(producer);
    }

    // so is a print cancelled after it has produced its last row but before the stream has taken it
    {
        import manager.console.table : TablePrint;

        static final class FinishedPrint : TablePrint
        {
        nothrow @nogc:
            ~this() {}

            this(Session s)
            {
                super(s);
                table.add_column("value");
                start();
            }

            override void walk()
            {
                begin_block(1);
                if (!row("abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz"))
                    return;
                if (!row("zyxwvutsrqponmlkjihgfedcbazyxwvutsrqponmlkjihgfedcbazyxwvutsrqponmlkjihgfedcbazyxwvutsrqponmlkjihgfedcba"))
                    return;
                end(0);
            }
        }
        stream.limit = stream.output.length + min_tx_request;
        FinishedPrint print = alloc!FinishedPrint(session);
        assert(session.output_busy, "the tail waits for the stream");
        print.request_cancel();
        assert(!session.output_busy && print.update() == CommandCompletionState.finished, "cancelling releases the tail");
        free(print);
        stream.limit = size_t.max;
    }

    // a session torn down with text held, its stream stalled and a print running leaves no handler on the stream
    {
        stream.limit = stream.output.length;
        session.write_line("held");
        import manager.console.table : print_table, Table;
        Table table;
        table.add_column("name");
        table.add_row();
        table.cell("row");
        CommandState print = print_table(session, table);
        assert(session.output_busy && stream.tx_handler !is null);
        session.destroy();
        foreach (_; 0 .. 4)
            sessions.update_all();
        assert(stream.tx_handler is null, "a destroyed session leaves no handler on its stream");
        free(print);
        stream.limit = size_t.max;
    }

    StringSession temporary = console.createSession!StringSession();
    Variant result;
    console.execute(temporary, ":exit", result);
    console.destroy_session(temporary);
    sessions.update_all();

    stream.destroy();
    Collection!Stream().update_all();
}
