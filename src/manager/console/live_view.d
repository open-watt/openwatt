module manager.console.live_view;

import urt.array;
import urt.string;
import urt.string.ansi;
import urt.string.format : tconcat, tformat;
import urt.time;
import urt.util : min;

import manager.console.command;
import manager.console.session;

nothrow @nogc:


enum LiveViewMode : ubyte
{
    auto_,       // fullscreen if cursor support, dumb fallback otherwise
    fullscreen,  // alternate screen, absolute positioning
    inline_,     // cursor-up rewrite, last render persists on exit
}

class LiveViewState : CommandState
{
nothrow @nogc:

    ~this() {}

    this(Session session, Command* command, LiveViewMode mode = LiveViewMode.auto_)
    {
        super(session, command);
        _has_cursor = (session.features & ClientFeatures.cursor) != 0;
        _mode = mode;
        _deferred_auto = (_mode == LiveViewMode.auto_);
    }

    abstract uint content_height();

    abstract void render_content(uint offset, uint count, uint width);

protected:

    uint header_rows()
        => 0;

    const(char)[] status_text()
        => null;

    bool continuous_redraw()
        => true;

    final void request_redraw()
    {
        _redraw_requested = true;
    }

    void poll()
    {
    }

    bool handle_key(const(char)[] seq)
        => false;

    final void ensure_visible(uint row)
    {
        uint dh = data_height();
        if (row < _scroll_offset)
            _scroll_offset = row;
        else if (row >= _scroll_offset + dh)
            _scroll_offset = row - dh + 1;
        _follow = false;
    }

    override CommandCompletionState update()
    {
        if (_cancelled || _quit)
            return leave();

        if (_deferred_auto)
        {
            _deferred_auto = false;
            if (_has_cursor)
            {
                uint ch = content_height();
                uint h = session.height();
                // +1 for status bar, +header_rows() for sticky header
                _mode = (ch + 1 + header_rows() >= h) ? LiveViewMode.fullscreen : LiveViewMode.inline_;
            }
            if (_mode == LiveViewMode.fullscreen && _has_cursor)
                session.write_output("\x1b[?1049h\x1b[2J\x1b[?25l", false);
        }

        // input and content hold still while a frame is on its way out, so it shows one state
        if (!_drawing)
        {
            _quit = !process_input();
            if (_quit)
                return leave();
            poll();
        }

        if ((session.width() != _width || session.height() != _height) && (!_drawing || session.offer_output(end_update, false)))
        {
            _width = session.width();
            _height = session.height();
            if (_drawing)
                _prev_inline_height = _row;
            _drawing = false;
            request_redraw();
        }

        if (!_drawing && !continuous_redraw() && (!_redraw_requested || session.output_busy()))
            return CommandCompletionState.in_progress;

        if (_has_cursor)
            draw();
        else
        {
            draw_dumb();
            _redraw_requested = false;
        }
        return CommandCompletionState.in_progress;
    }

    override void request_cancel()
    {
        _cancelled = true;
    }

protected:
    uint _scroll_offset;
    bool _follow = true;

private:
    enum end_update = "\x1b[0m\x1b[?25h\x1b[?2026l";

    LiveViewMode _mode;
    bool _has_cursor;
    bool _cancelled;
    bool _quit;
    bool _deferred_auto;
    bool _redraw_requested = true;
    bool _drawing;              // the terminal holds an open update, _row of the frame's _rows drawn so far
    ushort _width;
    ushort _height;
    uint _row;
    uint _rows;
    uint _content_rows;
    uint _prev_inline_height;
    MonoTime _last_dumb_print;

    bool process_input()
    {
        char[64] buf = void;
        auto n = session.read_input(buf[]);
        if (n <= 0)
            return true;

        for (size_t i = 0; i < n; ++i)
        {
            if (buf[i] == 'q' || buf[i] == '\x03')
                return false;

            size_t consumed;
            const(char)[] seq;
            if (size_t ansi_len = parse_ansi_code(buf[i .. n]))
            {
                seq = buf[i .. i + ansi_len];
                consumed = ansi_len;
            }
            else
            {
                seq = buf[i .. i + 1];
                consumed = 1;
            }

            if (handle_key(seq))
                request_redraw();
            else
            {
                auto page = session.height() > 2 ? session.height() - 2 : 1;
                if (seq[] == ANSI_ARROW_UP)
                {
                    if (_scroll_offset > 0)
                        --_scroll_offset;
                    _follow = false;
                    request_redraw();
                }
                else if (seq[] == ANSI_ARROW_DOWN)
                {
                    ++_scroll_offset;
                    uint ch = content_height();
                    uint dh = data_height();
                    if (ch > dh && _scroll_offset >= ch - dh)
                        _follow = true;
                    request_redraw();
                }
                else if (seq[] == ANSI_PGUP)
                {
                    _scroll_offset = _scroll_offset > page ? _scroll_offset - page : 0;
                    _follow = false;
                    request_redraw();
                }
                else if (seq[] == ANSI_PGDN)
                {
                    _scroll_offset += page;
                    request_redraw();
                }
                else if (seq[] == ANSI_HOME1 || seq[] == ANSI_HOME2 || seq[] == ANSI_HOME3)
                {
                    _scroll_offset = 0;
                    _follow = false;
                    request_redraw();
                }
                else if (seq[] == ANSI_END1 || seq[] == ANSI_END2 || seq[] == ANSI_END3)
                {
                    _follow = true;
                    request_redraw();
                }
            }

            i += consumed - 1;
        }
        return true;
    }

    uint visible_height()
    {
        uint h = session.height();
        if (_mode == LiveViewMode.fullscreen)
            return h > 2 ? h - 1 : 1;  // -1 status bar
        else
            return h > 2 ? h - 2 : 1;
    }

    uint data_height()
    {
        uint vh = visible_height();
        uint hdr = header_rows();
        return vh > hdr ? vh - hdr : 0;
    }

    void clamp_scroll()
    {
        uint ch = content_height();
        uint dh = data_height();
        if (_follow && ch > dh)
            _scroll_offset = ch - dh;
        if (ch > dh && _scroll_offset > ch - dh)
            _scroll_offset = ch - dh;
        if (ch <= dh)
            _scroll_offset = 0;
    }

    // a view that repaints only on a change draws row by row as the client makes room, over several updates if need be
    void draw()
    {
        if (!_drawing && !begin_frame())
            return;

        bool whole = continuous_redraw();
        if (whole)
            render_content(_scroll_offset, _rows, _width);
        else for (; ; ++_row)
        {
            if (!session.output_ready())
                return;
            if (_row == _rows)
                break;
            render_content(_scroll_offset + _row, 1, _width);
        }

        session.write_output("\x1b[J", false);
        if (_mode == LiveViewMode.fullscreen)
            draw_status();
        _prev_inline_height = _rows + header_rows();
        _drawing = !session.write_output(end_update, false) && !whole;
        if (session.take_output_lost())
            request_redraw();
    }

    bool begin_frame()
    {
        _redraw_requested = false;
        bool fullscreen = _mode == LiveViewMode.fullscreen;
        if (fullscreen && (_height < 3 || _width < 10))
            return false;

        clamp_scroll();
        _content_rows = content_height();
        _rows = min(_content_rows, data_height());
        _row = 0;
        _drawing = true;
        session.take_output_lost();

        session.write_output("\x1b[?2026h", false);
        if (fullscreen)
            session.write_output("\x1b[?25l\x1b[1;1H", false);
        else if (_prev_inline_height > 0)
            session.write_output(tformat("\x1b[{0}A\r", _prev_inline_height), false);
        return true;
    }

    void draw_status()
    {
        const(char)[] extra = status_text();
        session.write_output(tformat("\x1b[{0};1H\x1b[7m\x1b[K {1}{2}rows {3}-{4} of {5} | q=quit up/down=scroll",
            _height, extra, extra ? " | " : "", _scroll_offset + 1, _scroll_offset + _rows, _content_rows), false);
    }

    void draw_dumb()
    {
        auto now = getTime();
        if (_last_dumb_print != MonoTime.init && now - _last_dumb_print < 2.seconds)
            return;
        _last_dumb_print = now;

        session.write_output("", true);
        uint ch = content_height();
        render_content(0, ch, session.width());
    }

    // the view stays until the terminal's restore is accepted, unless the session itself is going
    CommandCompletionState leave()
    {
        if (_has_cursor)
        {
            // a view that repaints anyway does not notice when the end of its last update was refused
            const(char)[] close = _drawing || continuous_redraw() ? end_update : null;
            const(char)[] screen;
            if (_mode == LiveViewMode.fullscreen)
                screen = tformat("\x1b[?1049l\x1b[{0};1H\x1b[K\r\n", session.height() ? session.height() : 24);
            else if (_mode == LiveViewMode.inline_)
                screen = "\r";
            const(char)[] restore = tconcat(close, screen, "\x1b[?25h");
            if (!session.offer_output(restore, false))
            {
                if (!session.closing())
                    return _cancelled ? CommandCompletionState.cancel_pending : CommandCompletionState.in_progress;
                session.write_output(restore, false);
            }
        }
        return _cancelled ? CommandCompletionState.cancelled : CommandCompletionState.finished;
    }
}

final class TextViewState : LiveViewState
{
nothrow @nogc:

    ~this() {}

    alias LineArray = Array!(MutableString!0);

    this(Session session, Command* command, LineArray* lines, bool word_wrap = false, LiveViewMode mode = LiveViewMode.auto_)
    {
        super(session, command, mode);
        _lines = lines;
        _word_wrap = word_wrap;
        _follow = true;
    }

    override uint content_height()
    {
        if (_word_wrap)
        {
            uint total = 0;
            auto w = session.width();
            if (w == 0) w = 80;
            foreach (ref line; (*_lines)[])
            {
                uint len = cast(uint)line.length;
                total += len == 0 ? 1 : (len + w - 1) / w;
            }
            return total;
        }
        return cast(uint)_lines.length;
    }

    override void render_content(uint offset, uint count, uint width)
    {
        if (_word_wrap)
            draw_wrapped(offset, count, width);
        else
            draw_scrollable(offset, count, width);
    }

    override const(char)[] status_text()
    {
        uint total = cast(uint)_lines.length;
        if (_word_wrap)
            return tconcat(total, " lines (wrapped)");
        return tconcat(total, " lines");
    }

    // left/right for horizontal scroll in non-word-wrapped mode
    override bool handle_key(const(char)[] seq)
    {
        if (_word_wrap)
            return false;

        if (seq[] == ANSI_ARROW_LEFT)
        {
            if (_h_scroll > 0)
                --_h_scroll;
            return true;
        }
        if (seq[] == ANSI_ARROW_RIGHT)
        {
            ++_h_scroll;
            return true;
        }
        return false;
    }

private:
    LineArray* _lines;
    bool _word_wrap;
    uint _h_scroll;

    void draw_wrapped(uint offset, uint count, uint width)
    {
        if (width == 0) width = 80;

        uint wrapped_line = 0;
        uint src_line = 0;
        uint sub_offset = 0;

        while (src_line < _lines.length && wrapped_line < offset)
        {
            uint len = cast(uint)(*_lines)[src_line].length;
            uint lines_for = len == 0 ? 1 : (len + width - 1) / width;
            if (wrapped_line + lines_for > offset)
            {
                sub_offset = (offset - wrapped_line) * width;
                wrapped_line = offset;
                break;
            }
            wrapped_line += lines_for;
            ++src_line;
        }

        uint drawn = 0;
        while (drawn < count && src_line < _lines.length)
        {
            const(char)[] text = (*_lines)[src_line][];
            uint pos = sub_offset;
            sub_offset = 0;

            if (text.length == 0)
            {
                session.write_output("\x1b[2K", false);
                session.write_output("", true);
                ++drawn;
            }
            else
            {
                while (pos < text.length && drawn < count)
                {
                    uint end = pos + width;
                    if (end > text.length) end = cast(uint)text.length;
                    session.write_output("\x1b[2K", false);
                    session.write_output(text[pos .. end], true);
                    pos = end;
                    ++drawn;
                }
            }
            ++src_line;
        }

        while (drawn < count)
        {
            session.write_output("\x1b[2K", false);
            session.write_output("", true);
            ++drawn;
        }
    }

    void draw_scrollable(uint offset, uint count, uint width)
    {
        import urt.string.ansi : visible_slice;

        foreach (i; offset .. offset + count)
        {
            session.write_output("\x1b[2K", false);
            if (i < _lines.length)
            {
                char[512] slice_buf = void;
                session.write_output((*_lines)[i][].visible_slice(slice_buf, _h_scroll, _h_scroll + width), true);
            }
            else
                session.write_output("", true);
        }
    }
}


version (unittest):

import urt.mem : alloc, free;

private __gshared bool g_repaints;

private CommandState view(Session session)
{
    static final class RowsState : LiveViewState
    {
    nothrow @nogc:
        ~this() {}
        this(Session session) { super(session, null); }

        override uint content_height()
            => 40;

        override void render_content(uint, uint count, uint)
        {
            char[78] row = '.';
            foreach (_; 0 .. count)
                session.write_output(row[], true);
        }

    protected:
        override bool continuous_redraw()
            => g_repaints;
    }

    return alloc!RowsState(session);
}

unittest
{
    import urt.mem.pagepool : Page, page_free;
    import manager.collection : Collection;
    import manager.console : Console;
    import router.stream : max_tx_page, TxRequest, TxStatus;

    Console* console = alloc!Console(null, StringLit!"test.view");
    console.register_command!view("/", cast(void*)null);

    static void drain(ProducerSession session, ref Array!char output)
    {
        TxStatus status;
        while (Page* page = session.produce(TxRequest(max_tx_page), status))
        {
            output ~= cast(const(char)[])page.data;
            page_free(page);
        }
    }

    // a view quitting with an update open while the session takes no more output
    static ProducerSession blocked(Console* console, const(char)[] key)
    {
        ProducerSession session = console.createSession!ProducerSession();
        session.set_features(terminal_features(TerminalProfile.vt100), 80, 30);
        session.show_prompt(true);
        session.feed_input("/view\n");
        Array!char output;
        drain(session, output);
        foreach (_; 0 .. 8)
            session.update();
        while (session.write_output(".", false)) {}
        session.feed_input(key);
        foreach (_; 0 .. 4)
            session.update();
        assert(!session.is_idle, "the view waits for room to restore the terminal");
        return session;
    }

    static size_t last(const(char)[] text, const(char)[] what)
    {
        size_t at = text.length;
        while (at-- > 0)
            if (text[at .. $].startsWith(what))
                return at;
        return text.length;
    }

    static immutable string[2] keys = ["q", "\x03"];
    foreach (repaints; 0 .. 2)
    {
        g_repaints = repaints != 0;
        foreach (key; keys)
        {
            ProducerSession session = blocked(console, key);
            Array!char output;
            foreach (_; 0 .. 20)
            {
                drain(session, output);
                session.update();
            }
            assert(session.is_idle);
            size_t opened = last(output[], "\x1b[?2026h");
            size_t closed = last(output[], "\x1b[?2026l");
            size_t left = last(output[], "\x1b[?1049l");
            assert(opened < closed && closed < left && left < output.length, "the update closes, then the screen is restored");
            assert(output[][left .. $].ends_with("\x1b[?25h[/]"), "the prompt comes last");
            console.destroy_session(session);

            // a session that is going does not wait for its client
            session = blocked(console, key);
            session.close_session();
            assert(session.is_idle && !session.attached);

            session = blocked(console, key);
            session.destroy();
            assert(session.is_idle);
            Collection!Session().update_all();
        }
    }
    free(console);
}
