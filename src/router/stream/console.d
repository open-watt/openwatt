module router.stream.console;

import urt.io;
import urt.log;
import urt.mem;
import urt.string : StringLit;
import urt.string;
import urt.string.ansi;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.console;
import manager.console.session;
import manager.plugin;

import router.stream;

version (Windows)
{
    import urt.atomic;
    import urt.internal.sys.windows;
    import urt.sync.semaphore;
    import urt.thread;

    extern(Windows) nothrow @nogc
    {
        BOOL SetConsoleOutputCP(UINT wCodePageID);
        BOOL CancelSynchronousIo(HANDLE hThread);
        BOOL RegisterWaitForSingleObject(HANDLE* phNewWaitObject, HANDLE hObject, WAITORTIMERCALLBACK callback, void* context, ULONG dwMilliseconds, ULONG dwFlags);
    }
}
else version (Posix)
{
    import urt.internal.stdc.errno : EAGAIN, EINTR, EPERM;
    import urt.internal.sys.posix;
    import urt.internal.sys.posix.termios;
    import urt.result : Result, errno_result;

    import manager.reactor : IoReady;
}

nothrow @nogc:


enum ConsoleInput : ubyte
{
    none,
    stdin,
}

enum ConsoleOutput : ubyte
{
    stdout,
    stderr,
}


final class ConsoleStream : Stream
{
    alias Properties = AliasSeq!(Prop!("input", input),
                                 Prop!("output", output));
nothrow @nogc:

    ~this() {}

    enum type_name = "console";
    enum path = "/stream/console";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!ConsoleStream, id, flags);
    }

    final ConsoleInput input() const pure
        => _input;
    final void input(ConsoleInput value)
    {
        if (_input == value)
            return;
        _input = value;
        mark_set!(typeof(this), "input");
        restart();
    }

    final ConsoleOutput output() const pure
        => _output;
    final void output(ConsoleOutput value)
    {
        if (_output == value)
            return;
        _output = value;
        mark_set!(typeof(this), "output");
        restart();
    }

    override TerminalChannel* terminal_channel()
        => _input == ConsoleInput.stdin ? &_terminal : null;

    override ptrdiff_t transmit(const(void)[] data)
        => write_console(cast(const(char)[])data);

    override CompletionStatus startup()
    {
        version (Windows)
        {
            _h_stdout = GetStdHandle(STD_OUTPUT_HANDLE);
            _h_stderr = GetStdHandle(STD_ERROR_HANDLE);
        }
        if (_input == ConsoleInput.stdin)
        {
            setup_terminal();
            _terminal.pending_events |= TerminalEvents.features_changed | TerminalEvents.resized;
            version (Embedded) {}
            else
                listen();
        }
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        version (Embedded) {}
        else
            stop_listening();
        version (Windows)
            _reader.close();
        if (_input == ConsoleInput.stdin)
            restore_terminal();
        return CompletionStatus.complete;
    }

protected:
    version (Embedded) {}
    else
    override void rx_handler_changed()
    {
        if (!running)
            return;
        if (rx_handler)
            listen();
        else
            stop_listening();
    }

private:
    TerminalChannel _terminal;
    ConsoleInput _input = ConsoleInput.stdin;
    ConsoleOutput _output = ConsoleOutput.stdout;
    bool _terminal_restored;

    version (Windows)
    {
        HANDLE _h_stdin;
        HANDLE _h_stdout;
        HANDLE _h_stderr;
        DWORD _original_input_mode;
        DWORD _original_output_mode;
        DWORD _original_stderr_mode;
        HANDLE _wait;
        BlockingReader _reader;
        bool _stdin_is_console;

        __gshared ubyte _doorbell;
    }
    else version (Posix)
    {
        termios _original_termios;
        int _original_input_flags = -1;
        bool _termios_configured;
        bool _watching;
        bool _replaying;
    }

    void setup_terminal()
    {
        _terminal_restored = false;

        version (Windows)
        {
            _h_stdin = GetStdHandle(STD_INPUT_HANDLE);

            _terminal.features = cast(ClientFeatures)(ClientFeatures.crlf | ClientFeatures.ansi);

            SetConsoleOutputCP(65001); // UTF-8

            _stdin_is_console = GetConsoleMode(_h_stdin, &_original_input_mode) != 0;
            GetConsoleMode(_h_stdout, &_original_output_mode);
            GetConsoleMode(_h_stderr, &_original_stderr_mode);

            SetConsoleMode(_h_stdout, _original_output_mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
            SetConsoleMode(_h_stderr, _original_stderr_mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
            SetConsoleMode(_h_stdin, ENABLE_WINDOW_INPUT | ENABLE_EXTENDED_FLAGS | ENABLE_QUICK_EDIT_MODE);

            CONSOLE_SCREEN_BUFFER_INFO csbi;
            if (GetConsoleScreenBufferInfo(_h_stdout, &csbi))
            {
                _terminal.width = cast(uint)(csbi.srWindow.Right - csbi.srWindow.Left + 1);
                _terminal.height = cast(uint)(csbi.srWindow.Bottom - csbi.srWindow.Top + 1);
            }
        }
        else version (Posix)
        {
            _termios_configured = false;
            if (tcgetattr(STDIN_FILENO, &_original_termios) == 0)
            {
                termios raw = _original_termios;
                raw.c_lflag &= ~(ICANON | ECHO);
                raw.c_cc[VMIN] = 0;
                raw.c_cc[VTIME] = 0;
                _termios_configured = tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0;
            }

            _original_input_flags = fcntl(STDIN_FILENO, F_GETFL, 0);
            if (_original_input_flags >= 0)
                fcntl(STDIN_FILENO, F_SETFL, _original_input_flags | O_NONBLOCK);

            _terminal.features = cast(ClientFeatures)(ClientFeatures.crlf | ClientFeatures.ansi);
        }
    }

    void restore_terminal()
    {
        if (_terminal_restored)
            return;

        version (Windows)
        {
            SetConsoleMode(_h_stdin, _original_input_mode);
            SetConsoleMode(_h_stdout, _original_output_mode);
            SetConsoleMode(_h_stderr, _original_stderr_mode);
        }
        else version (Posix)
        {
            if (_termios_configured)
                tcsetattr(STDIN_FILENO, TCSANOW, &_original_termios);
            if (_original_input_flags >= 0)
                fcntl(STDIN_FILENO, F_SETFL, _original_input_flags);
        }

        _terminal_restored = true;
    }

    ptrdiff_t write_console(const(char)[] text)
    {
        if (text.length == 0)
            return 0;

        version (Windows)
        {
            DWORD written, mode;
            HANDLE output = _output == ConsoleOutput.stderr ? _h_stderr : _h_stdout;
            if (GetConsoleMode(output, &mode))
            {
                if (!WriteConsoleA(output, text.ptr, cast(DWORD)text.length, &written, null))
                    return -1;
            }
            else if (!WriteFile(output, text.ptr, cast(DWORD)text.length, &written, null))
                return -1;
            return cast(ptrdiff_t)written;
        }
        else version (Posix)
            return urt.internal.sys.posix.write(_output == ConsoleOutput.stderr ? STDERR_FILENO : STDOUT_FILENO, text.ptr, text.length);
        else
            return urt.io.write(text);
    }

    version (Windows)
    {
        void listen()
        {
            if (!rx_handler || _input != ConsoleInput.stdin)
                return;
            if (!_stdin_is_console)
            {
                if (_reader.is_open)
                    ring(_doorbell);
                else if (!_reader.open(_h_stdin, _doorbell))
                    log.error("failed to start reading stdin");
            }
            else if (!_wait && !RegisterWaitForSingleObject(&_wait, _h_stdin, &console_signalled, null, INFINITE, WT_EXECUTEINWAITTHREAD | WT_EXECUTEONLYONCE))
                log.error("failed to wait on the console, error ", GetLastError());
        }

        void stop_listening()
        {
            if (_wait)
                UnregisterWaitEx(_wait, INVALID_HANDLE_VALUE);
            _wait = null;
        }

        extern(Windows) static void console_signalled(void*, BOOLEAN)
        {
            ring(_doorbell);
        }

        static void sweep(MonoTime when)
        {
            foreach (ConsoleStream stream; Collection!ConsoleStream().values)
            {
                if (stream.running && stream._input == ConsoleInput.stdin)
                    stream.receive(when);
            }
        }

        void receive(MonoTime when)
        {
            if (!_stdin_is_console)
            {
                const(void)[] chunk = rx_handler ? _reader.chunk : null;
                if (!chunk.length)
                    return;
                incoming(chunk, when);
                if (_reader.is_open)
                    _reader.next();
                return;
            }
            // the handle stays signalled while it holds input, so each wait is for one signal and follows the read
            stop_listening();
            ubyte[256] buffer = void;
            while (running && rx_handler)
            {
                ptrdiff_t bytes = read_console_input(buffer[]);
                if (bytes <= 0)
                    break;
                incoming(buffer[0 .. bytes], when);
            }
            if (running)
                listen();
        }

        ptrdiff_t read_console_input(void[] buffer) // @suppress(dscanner.confusing.builtin_property_names)
        {
            DWORD num_events = 0;
            GetNumberOfConsoleInputEvents(_h_stdin, &num_events);
            if (num_events == 0)
                return 0;

            char[] out_buf = cast(char[])buffer;
            size_t out_pos = 0;

            enum longest_key = "\x1b[1;5D".length;
            INPUT_RECORD[32] events = void;
            DWORD events_read;
            // a batch may turn wholly into the longest sequence, so one that might not fit waits for the next call
            while (num_events && out_pos + events.length * longest_key <= out_buf.length && ReadConsoleInputA(_h_stdin, events.ptr, num_events < events.length ? num_events : events.length, &events_read))
            {
                num_events -= events_read;

                for (DWORD i = 0; i < events_read; ++i)
                {
                    if (events[i].EventType == WINDOW_BUFFER_SIZE_EVENT)
                    {
                        // re-query actual visible window size (not buffer size)
                        CONSOLE_SCREEN_BUFFER_INFO csbi;
                        if (GetConsoleScreenBufferInfo(_h_stdout, &csbi))
                        {
                            _terminal.width = cast(uint)(csbi.srWindow.Right - csbi.srWindow.Left + 1);
                            _terminal.height = cast(uint)(csbi.srWindow.Bottom - csbi.srWindow.Top + 1);
                        }
                        _terminal.pending_events |= TerminalEvents.resized;
                        continue;
                    }

                    if (events[i].EventType != KEY_EVENT || !events[i].KeyEvent.bKeyDown)
                        continue;

                    char ch = events[i].KeyEvent.AsciiChar;
                    if (ch != 0)
                    {
                        if (out_pos < out_buf.length)
                            out_buf[out_pos++] = ch;
                    }
                    else
                    {
                        WORD vk = events[i].KeyEvent.wVirtualKeyCode;
                        DWORD controlKeyState = events[i].KeyEvent.dwControlKeyState;

                        // translate virtual keys to ANSI sequences
                        const(char)[] seq;
                        if (vk == VK_UP)
                            seq = ANSI_ARROW_UP;
                        else if (vk == VK_DOWN)
                            seq = ANSI_ARROW_DOWN;
                        else if (vk == VK_LEFT)
                        {
                            if (controlKeyState & (LEFT_CTRL_PRESSED | RIGHT_CTRL_PRESSED))
                                seq = "\x1b[1;5D";
                            else
                                seq = ANSI_ARROW_LEFT;
                        }
                        else if (vk == VK_RIGHT)
                        {
                            if (controlKeyState & (LEFT_CTRL_PRESSED | RIGHT_CTRL_PRESSED))
                                seq = "\x1b[1;5C";
                            else
                                seq = ANSI_ARROW_RIGHT;
                        }
                        else if (vk == VK_HOME)
                            seq = ANSI_HOME1;
                        else if (vk == VK_END)
                            seq = ANSI_END1;
                        else if (vk == VK_DELETE)
                        {
                            if (controlKeyState & (LEFT_CTRL_PRESSED | RIGHT_CTRL_PRESSED))
                                seq = "\x1b[3;5~";
                            else
                                seq = ANSI_DEL;
                        }
                        else if (vk == VK_PRIOR)
                            seq = ANSI_PGUP;
                        else if (vk == VK_NEXT)
                            seq = ANSI_PGDN;
                        else if (vk == VK_BACK)
                        {
                            if (controlKeyState & (LEFT_CTRL_PRESSED | RIGHT_CTRL_PRESSED))
                                seq = "\x17"; // Ctrl+Backspace → Ctrl+W
                            else
                                seq = "\b";
                        }

                        if (seq.length > 0 && out_pos + seq.length <= out_buf.length)
                        {
                            out_buf[out_pos .. out_pos + seq.length] = seq;
                            out_pos += seq.length;
                        }
                    }
                }
            }

            return cast(ptrdiff_t)out_pos;
        }
    }
    else version (Posix)
    {
        void listen()
        {
            if (!rx_handler || _input != ConsoleInput.stdin || _watching || _replaying)
                return;
            Result watched = g_app.reactor.watch_fd(STDIN_FILENO, false, &stdin_ready);
            _watching = watched.succeeded;
            if (_watching)
                return;
            stat_t info;
            if (watched.system_code != EPERM || fstat(STDIN_FILENO, &info) != 0 || !never_waits(info))
            {
                log.error("failed to watch stdin, error ", watched.system_code);
                return;
            }
            _replaying = true;
            g_app.schedule(getTime(), &replay);
        }

        // epoll cannot watch a file or /dev/null, but reading either returns at once
        static bool never_waits(ref const stat_t info)
        {
            enum type_mask = 0xF000, char_device = 0x2000, null_device = 1 << 8 | 3;
            return S_ISREG(info.st_mode) || ((info.st_mode & type_mask) == char_device && info.st_rdev == null_device);
        }

        void stop_listening()
        {
            if (_watching)
                g_app.unwatch_io(STDIN_FILENO);
            if (_replaying)
                g_app.cancel(&replay);
            _watching = false;
            _replaying = false;
        }

        // one read per wake; the watch raises again while more remains
        void stdin_ready(IoReady ready)
        {
            ubyte[512] buffer = void;
            ptrdiff_t bytes = urt.internal.sys.posix.read(STDIN_FILENO, buffer.ptr, buffer.length);
            if (bytes > 0)
                return incoming(buffer[0 .. bytes], getTime());
            if (bytes == 0)
            {
                // a drained terminal reads as nothing; from anything else that is the end, which would raise for ever
                if (_termios_configured && !(ready & IoReady.error))
                    return;
            }
            else
            {
                immutable uint error = errno_result().system_code;
                if (error == EAGAIN || error == EINTR)
                    return;
            }
            stop_listening();
        }

        void replay(MonoTime)
        {
            _replaying = false;
            ubyte[512] buffer = void;
            ptrdiff_t bytes = urt.internal.sys.posix.read(STDIN_FILENO, buffer.ptr, buffer.length);
            if (bytes < 0)
                log.error("failed to read stdin");
            if (bytes <= 0)
                return;
            incoming(buffer[0 .. bytes], getTime());
            if (!running || !rx_handler || _replaying)
                return;
            _replaying = true;
            g_app.schedule(getTime(), &replay);
        }
    }
}

struct ConsoleStreamModule
{
    mixin DeclareStaticModule!"stream.console";
nothrow @nogc:

    static void init()
    {
        g_app.register_enum!ConsoleInput();
        g_app.register_enum!ConsoleOutput();
        g_app.console.register_collection!ConsoleStream();
        version (Windows)
            ConsoleStream._doorbell = register_doorbell(&ConsoleStream.sweep, EventPriority.bulk);
    }
}

version (unittest)
void test_console_rx(Application app)
{
    import urt.array : Array;

    static struct Sink
    {
    nothrow @nogc:
        void take(Stream, const(void)[] data, MonoTime)
        {
            got ~= cast(const(char)[])data;
        }
        Array!char got;
    }

    version (Windows)
    {
        HANDLE read_end, write_end, original = GetStdHandle(STD_INPUT_HANDLE);
        assert(CreatePipe(&read_end, &write_end, null, 0) && SetStdHandle(STD_INPUT_HANDLE, read_end));
        scope (exit)
        {
            SetStdHandle(STD_INPUT_HANDLE, original);
            CloseHandle(read_end);
        }
        void put(const(char)[] text)
        {
            DWORD written;
            assert(WriteFile(write_end, text.ptr, cast(DWORD)text.length, &written, null) && written == text.length);
        }
        void end_input()
            => cast(void)CloseHandle(write_end);
        bool ended(ConsoleStream stream)
            => WaitForSingleObject(stream._reader._thread, 0) == 0;
        // a thread also has I/O pending while it starts, so this says nothing before the first delivery
        bool blocked(ConsoleStream stream)
        {
            BOOL pending;
            return GetThreadIOPendingFlag(stream._reader._thread, &pending) && pending;
        }
    }
    else
    {
        int[2] fds;
        immutable int original = dup(STDIN_FILENO);
        assert(pipe(fds.ptr) == 0 && dup2(fds[0], STDIN_FILENO) == STDIN_FILENO);
        close(fds[0]);
        scope (exit)
        {
            dup2(original, STDIN_FILENO);
            close(original);
        }
        void put(const(char)[] text)
        {
            assert(urt.internal.sys.posix.write(fds[1], text.ptr, text.length) == text.length);
        }
        void end_input()
            => cast(void)close(fds[1]);
        bool ended(ConsoleStream stream)
            => !stream._watching && !stream._replaying;
        bool blocked(ConsoleStream stream)
            => stream._watching;
    }

    bool pump(scope bool delegate() nothrow @nogc done)
    {
        for (MonoTime limit = getTime() + 2.seconds; !done(); )
        {
            if (getTime() >= limit)
                return false;
            app.wait_for_wake(getTime() + msecs(10));
            app.process_due();
            app.process_events();
        }
        return true;
    }

    bool idle()
    {
        immutable MonoTime until = getTime() + msecs(50);
        return pump(() => getTime() >= until);
    }

    ConsoleStream open(ConsoleInput input = ConsoleInput.stdin)
    {
        auto stream = Collection!ConsoleStream().alloc("console-rx");
        stream.input = input;
        Collection!ConsoleStream().add(stream);
        Collection!Stream().update_all();
        assert(stream.running);
        return stream;
    }

    void close_stream(ConsoleStream stream)
    {
        stream.destroy();
        Collection!Stream().update_all();
    }

    // a stream that closes while its read waits, or takes no input, leaves it for the next one
    Sink sink;
    auto stream = open();
    stream.rx_handler(&sink.take);
    put("first");
    assert(pump(() => sink.got[] == "first"));
    assert(pump(() => blocked(stream)));
    sink.got.clear();
    immutable MonoTime closing = getTime();
    close_stream(stream);
    assert(getTime() - closing < 1.seconds);

    version (linux)
    {
        // a pipe that cannot be watched is not read as a file, and the next handler watches it
        assert(app.reactor.watch_fd(STDIN_FILENO, false, delegate(IoReady) {}));
        stream = open();
        stream.rx_handler(&sink.take);
        assert(ended(stream));
        app.unwatch_io(STDIN_FILENO);
        stream.release_rx_handler(&sink.take);
        stream.rx_handler(&sink.take);
        assert(stream._watching);
        close_stream(stream);
    }

    put("one");
    stream = open(ConsoleInput.none);
    stream.rx_handler(&sink.take);
    assert(idle() && sink.got.length == 0);
    close_stream(stream);

    stream = open();
    stream.rx_handler(&sink.take);
    assert(pump(() => sink.got[] == "one"));

    sink.got.clear();
    char[2000] text;
    foreach (i, ref c; text)
        c = cast(char)('a' + i % 26);
    put(text[]);
    assert(pump(() => sink.got.length == text.length) && sink.got[] == text[]);

    // what comes while no handler is installed waits for one, and the end comes after the last of it
    sink.got.clear();
    stream.release_rx_handler(&sink.take);
    put("held");
    end_input();
    assert(idle() && sink.got.length == 0);
    stream.rx_handler(&sink.take);
    assert(pump(() => sink.got[] == "held"));
    assert(pump(() => ended(stream)) && stream.running);
    close_stream(stream);

    version (linux)
    {
        // epoll refuses a file held in memory as it does one on disk
        immutable int file = memfd_create("console-rx", 0);
        assert(file >= 0 && pwrite(file, text.ptr, text.length, 0) == text.length && dup2(file, STDIN_FILENO) == STDIN_FILENO);
        close(file);
        sink.got.clear();
        stream = open();
        stream.rx_handler(&sink.take);
        assert(stream._replaying);
        assert(pump(() => ended(stream)) && sink.got[] == text[]);
        close_stream(stream);

        // block devices are numbered apart from character devices, so this is a RAM disk and not /dev/null
        stat_t disk;
        disk.st_mode = 0x6000;
        disk.st_rdev = 1 << 8 | 3;
        assert(!ConsoleStream.never_waits(disk));

        // epoll refuses these too, but only the first has an end
        static immutable char*[2] devices = [ "/dev/null", "/dev/zero" ];
        foreach (i, path; devices)
        {
            immutable int device = urt.internal.sys.posix.open(path, O_RDONLY);
            assert(device >= 0 && dup2(device, STDIN_FILENO) == STDIN_FILENO);
            close(device);
            sink.got.clear();
            stream = open();
            stream.rx_handler(&sink.take);
            assert(stream._replaying == (i == 0));
            assert(pump(() => ended(stream)) && sink.got.length == 0);
            close_stream(stream);
        }
    }
}


private:

version (unittest) version (Posix) extern(C)
{
    int pipe(int* fds);
    int dup(int fd);
    int dup2(int from, int to);
    int memfd_create(const(char)* name, uint flags);
}

// A pipe or a file signals nothing when it can be read, so a thread blocks in the read. It holds one chunk, and reads
// again once that is taken.
version (Windows)
struct BlockingReader
{
nothrow @nogc:
    @disable this(this);

    bool open(HANDLE file, ubyte doorbell)
    {
        if (!_taken.init())
            return false;
        _file = file;
        _doorbell = doorbell;
        atomicStore!(MemoryOrder.relaxed)(_length, 0u);
        atomicStore!(MemoryOrder.relaxed)(_stop, false);
        _thread = thread_spawn(&run);
        if (!_thread)
            _taken.destroy();
        return is_open;
    }

    void close()
    {
        if (!_thread)
            return;
        atomicStore!(MemoryOrder.release)(_stop, true);
        _taken.signal();
        // a cancel that comes before the read has begun does nothing, so it is repeated until the thread leaves
        while (WaitForSingleObject(_thread, 1) == WAIT_TIMEOUT)
            CancelSynchronousIo(_thread);
        thread_join(_thread);
        _thread = null;
        _taken.destroy();
    }

    bool is_open() const pure
        => _thread !is null;

    const(void)[] chunk() const
        => _buffer[0 .. atomicLoad!(MemoryOrder.acquire)(_length)];

    void next()
    {
        atomicStore!(MemoryOrder.relaxed)(_length, 0u);
        _taken.signal();
    }

private:
    Thread _thread;
    HANDLE _file;
    Semaphore _taken;
    shared uint _length;
    shared bool _stop;
    ubyte _doorbell;
    ubyte[512] _buffer;

    void run()
    {
        DWORD bytes;
        while (!atomicLoad!(MemoryOrder.acquire)(_stop) && ReadFile(_file, _buffer.ptr, _buffer.length, &bytes, null) && bytes)
        {
            atomicStore!(MemoryOrder.release)(_length, bytes);
            ring(_doorbell);
            _taken.wait();
        }
    }
}
