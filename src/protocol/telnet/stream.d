module protocol.telnet.stream;

import urt.array;
import urt.log;
import urt.mem;
import urt.mem.pagepool;
import urt.string;
import urt.time : Duration, MonoTime, getTime;

import manager : g_app;
import manager.base;
import manager.base : ObjectRef, Property;
import manager.collection;
import manager.console.session;

import router.stream;

version = TelnetDebug;

nothrow @nogc:


enum TelnetOptions : ubyte
{
    ECHO                = 1,
    SUPPRESS_GO_AHEAD   = 3,
    STATUS              = 5,
    TIMING_MARK         = 6,
    LOGOUT              = 18,
    TERMINAL_TYPE       = 24,
    WINDOW_SIZE         = 31,
    TERMINAL_SPEED      = 32,
    REMOTE_FLOW_CONTROL = 33,
    LINE_MODE           = 34,
    ENVIRONMENT         = 36,
    AUTHENTICATION      = 37,
    ENCRYPTION          = 38,
    CHARSET             = 42
}

enum TelnetRole : ubyte
{
    server,
    client,
}

final class TelnetStream : Stream
{
    alias Properties = AliasSeq!(Prop!("transport", transport),
                                 Prop!("role", role));
nothrow @nogc:

    ~this() {}

    enum type_name = "telnet";
    enum path = "/stream/telnet";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!TelnetStream, id, flags);
    }

    inout(Stream) transport() inout pure
        => _inner.get;

    final void transport(Stream value)
    {
        if (_inner.get is value)
            return;
        if (_inner)
            _inner.release_tx_handler(&provide_tx_page);
        if (_subscribed)
        {
            _inner.release_rx_handler(&inner_rx);
            _inner.unsubscribe(&inner_state_change);
            _subscribed = false;
        }
        _inner = value;
        mark_set!(typeof(this), "transport")();
        restart();
    }

    TelnetRole role() const pure
        => _role;

    final void role(TelnetRole value)
    {
        if (_role == value)
            return;
        _role = value;
        mark_set!(typeof(this), "role")();
        restart();
    }

    override TerminalChannel* terminal_channel()
    {
        return &_terminal;
    }

    final void set_terminal_state(uint width, uint height, ClientFeatures features, const(char)[] terminal_type)
    {
        bool first = !_terminal_aware;
        bool size_changed = (_terminal.width != width || _terminal.height != height);

        _terminal.width = width;
        _terminal.height = height;
        _terminal.features = features;
        if (terminal_type.length > 0)
        {
            _terminal_type.clear();
            _terminal_type ~= terminal_type;
            _terminal.terminal_type = _terminal_type[];
        }
        _terminal_aware = true;

        if (_role != TelnetRole.client || !_inner || !_inner.running)
            return;

        if (first)
        {
            will(TelnetOptions.TERMINAL_TYPE);
            will(TelnetOptions.WINDOW_SIZE);
            do_(TelnetOptions.ECHO);
            do_(TelnetOptions.SUPPRESS_GO_AHEAD);
            emit_naws();
        }
        else if (size_changed && (_server_state & (1UL << TelnetOptions.WINDOW_SIZE)))
            emit_naws();
    }

    final bool server_enabled(TelnetOptions opt)
        => (_server_state & _server_state_req & (1UL << opt)) != 0;

    final bool client_enabled(TelnetOptions opt)
        => (_client_state & _client_state_req & (1UL << opt)) != 0;

    // Stream API

    override ulong tx_link_speed() const
        => _inner ? _inner.tx_link_speed : 0;
    override ulong rx_link_speed() const
        => _inner ? _inner.rx_link_speed : 0;

    // the transport's room, less what is already held here on its way there
    override size_t tx_request() const
    {
        size_t room = _inner ? _inner.tx_request : 0;
        size_t held = tx_held();
        return room > held ? room - held : 0;
    }


protected:

    override bool validate() const pure
        => _inner !is null;

    override CompletionStatus startup()
    {
        if (!_inner || !_inner.running)
            return CompletionStatus.continue_;

        final switch (_role)
        {
            case TelnetRole.server:
                will(TelnetOptions.ECHO);
                dont(TelnetOptions.ECHO, true);
                will(TelnetOptions.SUPPRESS_GO_AHEAD);
                do_(TelnetOptions.TERMINAL_TYPE);
                do_(TelnetOptions.WINDOW_SIZE);
                do_(TelnetOptions.CHARSET);

                _terminal.features = cast(ClientFeatures)(ClientFeatures.crlf | ClientFeatures.ansi);
                _terminal.pending_events |= TerminalEvents.features_changed;
                break;

            case TelnetRole.client:
                // Naked client mode: send nothing proactively; respond passively.
                // set_terminal_state() upgrades to terminal-aware mode and advertises
                // WILL NAWS / WILL TTYPE / DO ECHO / DO SGA.
                if (_terminal_aware)
                {
                    will(TelnetOptions.TERMINAL_TYPE);
                    will(TelnetOptions.WINDOW_SIZE);
                    do_(TelnetOptions.ECHO);
                    do_(TelnetOptions.SUPPRESS_GO_AHEAD);
                    emit_naws();
                }
                break;
        }

        _inner.rx_handler(&inner_rx);
        _inner.subscribe(&inner_state_change);
        _subscribed = true;
        tx_handler_changed();

        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_inner)
            _inner.release_tx_handler(&provide_tx_page);
        g_app.cancel(&resume_rx);
        if (_subscribed)
        {
            _inner.release_rx_handler(&inner_rx);
            _inner.unsubscribe(&inner_state_change);
            _subscribed = false;
        }
        if (_inner && (_inner.flags & ObjectFlags.temporary))
            _inner.destroy();
        _server_state = 0;
        _server_state_req = 0;
        _client_state = 0;
        _client_state_req = 0;
        _tail.clear();
        _skip_subnegotiation = false;
        return CompletionStatus.complete;
    }

    // a consumer that returns takes what was held on the next pass, and the transport reads again after it
    override void rx_handler_changed()
    {
        Stream stream = _inner.get;
        if (!rx_handler || !_subscribed || !stream || stream.rx_handler is &inner_rx)
            return;
        g_app.cancel(&resume_rx);
        g_app.schedule(getTime(), &resume_rx);
    }

    override void queue_tx_page(Page* frame)
    {
        hold_tx(frame);
    }

    override void tx_handler_changed()
    {
        Stream stream = _inner.get;
        if (!stream || !stream.running)
            return;
        if (tx_source || tx_queued)
            stream.tx_handler(&provide_tx_page);
        else
            stream.release_tx_handler(&provide_tx_page);
    }

private:

    ObjectRef!Stream _inner;
    TerminalChannel _terminal;
    Array!char _terminal_type;
    Array!ubyte _tail;          // input not yet parsed: an incomplete sequence, or what arrived with no consumer
    bool _subscribed;
    bool _terminal_aware;
    bool _skip_subnegotiation;

    // strips IAC sequences; commands update the TerminalChannel and set pending events
    void inner_rx(Stream, const(void)[] data, MonoTime rx_time)
    {
        enum RawBufLen = 512;
        enum max_subnegotiation = 64;
        const(ubyte)[] input = cast(const(ubyte)[])data;
        while (input.length)
        {
            // with no consumer the rest waits unparsed, and the transport stops reading until one returns
            if (!rx_handler)
            {
                _tail ~= input;
                _inner.release_rx_handler(&inner_rx);
                return;
            }

            ubyte[RawBufLen] rawbuf = void;
            ubyte[RawBufLen] out_buf = void;

            // an incomplete sequence from the previous chunk leads this one
            size_t raw_len = _tail.length;
            if (raw_len > RawBufLen / 2)
                raw_len = RawBufLen / 2;
            rawbuf[0 .. raw_len] = _tail[0 .. raw_len];
            _tail.clear();
            size_t take = input.length < RawBufLen - raw_len ? input.length : RawBufLen - raw_len;
            rawbuf[raw_len .. raw_len + take] = input[0 .. take];
            input = input[take .. $];
            raw_len += take;

            size_t out_pos = 0;
            size_t i = 0;
            parse_loop: for (; i < raw_len; ++i)
            {
                if (_skip_subnegotiation)
                {
                    if (!find_subnegotiation_end(rawbuf[0 .. raw_len], i))
                        break;
                    _skip_subnegotiation = false;
                    ++i;
                }
                else if (rawbuf[i] == NVT.IAC)
                {
                    size_t iac_start = i;

                    if (i >= raw_len - 1)
                        break; // incomplete - save for next read

                    NVT cmd = cast(NVT)rawbuf[++i];
                    switch (cmd)
                    {
                        case NVT.NOP:
                            break;

                        case NVT.DM:
                            break;

                        case NVT.BRK:
                        case NVT.IP:
                            _terminal.pending_events |= TerminalEvents.interrupt;
                            break;

                        case NVT.AO:
                            break;

                        case NVT.AYT:
                            _inner.send_bytes("\a");
                            break;

                        case NVT.EC:
                            if (out_pos < out_buf.length)
                                out_buf[out_pos++] = '\b';
                            break;

                        case NVT.EL:
                            if (out_pos < out_buf.length)
                                out_buf[out_pos++] = '\x15'; // Ctrl+U - kill line
                            break;

                        case NVT.GA:
                            break;

                        case NVT.SB:
                            size_t sub_start = ++i;
                            if (!find_subnegotiation_end(rawbuf[0 .. raw_len], i))
                            {
                                if (i - sub_start <= max_subnegotiation)
                                    i = iac_start;
                                else
                                    _skip_subnegotiation = true;
                                break parse_loop;
                            }

                            if (i > sub_start && i - sub_start <= max_subnegotiation)
                                handle_subnegotiation(rawbuf[sub_start .. i]);
                            ++i;
                            break;

                        case NVT.WILL:
                        case NVT.WONT:
                        case NVT.DO:
                        case NVT.DONT:
                            if (i >= raw_len - 1)
                            {
                                i = iac_start;
                                break parse_loop;
                            }
                            TelnetOptions opt = cast(TelnetOptions)rawbuf[++i];
                            handle_option(cmd, opt);
                            break;

                        case cast(NVT)0xff: // escaped IAC
                            if (out_pos < out_buf.length)
                                out_buf[out_pos++] = 0xff;
                            break;

                        default:
                            writeWarningf("Unknown NVT command: \\\\x{0, 02x}", cast(ubyte)cmd);
                            break;
                    }
                }
                else
                {
                    if (out_pos < out_buf.length)
                        out_buf[out_pos++] = rawbuf[i];
                }
            }

            if (i < raw_len)
                _tail = rawbuf[i .. raw_len];
            incoming(out_buf[0 .. out_pos], rx_time);
        }
    }
    TelnetRole _role;

    ulong _server_state;
    ulong _server_state_req;
    ulong _client_state;
    ulong _client_state_req;

    // every byte may be an IAC, which doubles: half the grant carries payload and the other half is room to escape it
    Page* provide_tx_page(ref const TxRequest req, out TxStatus status)
    {
        size_t grant = req.bytes;
        TxRequest inner = TxRequest(grant / 2, req.deadline, req.headroom, req.tailroom + grant - grant / 2);
        Page* page;
        if (tx_line_queued)
        {
            page = take_queued_tx(inner, status, tx_source ? TxStatus.more : TxStatus.idle);
        }
        else
            page = request_tx_page(inner, status);
        if (!page)
            return null;

        sent(page.data);
        escape(page);
        return page;
    }

    // doubles each IAC in place, into the tailroom the request reserved
    static void escape(Page* page)
    {
        const(ubyte)[] input = cast(const(ubyte)[])page.data;
        size_t escaped = input.length;
        foreach (b; input)
            escaped += b == NVT.IAC;
        if (escaped == input.length)
            return;
        debug assert(escaped - input.length <= page.tailroom, "the request reserves room for every byte to double");
        ubyte* storage = cast(ubyte*)page;
        size_t source = page.offset + input.length;
        size_t destination = page.offset + escaped;
        while (source != destination)
        {
            ubyte b = storage[--source];
            storage[--destination] = b;
            if (b == NVT.IAC)
                storage[--destination] = b;
        }
        page.length = cast(ushort)escaped;
    }

    void resume_rx(MonoTime now)
    {
        Stream stream = _inner.get;
        if (!rx_handler || !_subscribed || !stream || stream.rx_handler is &inner_rx)
            return;
        Array!ubyte held = _tail.move;
        inner_rx(stream, held[], now);
        if (rx_handler && _subscribed)
            stream.rx_handler(&inner_rx);
    }

    void inner_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.destroyed)
        {
            _inner.release_tx_handler(&provide_tx_page);
            _inner.release_rx_handler(&inner_rx);
            _subscribed = false;
        }
        if (signal != StateSignal.offline)
            return;

        if (_inner && (_inner.flags & ObjectFlags.temporary))
        {
            _inner.release_tx_handler(&provide_tx_page);
            _inner.unsubscribe(&inner_state_change);
            _subscribed = false;
            _inner = null;
        }
        restart_deferred();
    }

    // Leave i on the terminator's IAC or on a trailing IAC that needs its next byte.
    static bool find_subnegotiation_end(const(ubyte)[] data, ref size_t i)
    {
        for (; i < data.length; ++i)
        {
            if (data[i] != NVT.IAC)
                continue;
            if (i + 1 == data.length)
                return false;
            if (data[i + 1] == NVT.SE)
                return true;
            ++i;
        }
        return false;
    }

    void handle_subnegotiation(ubyte[] sub)
    {
        size_t i = 1;
        while (i < sub.length && sub[i] != NVT.IAC)
            ++i;
        size_t length = i;
        for (; i < sub.length; ++i)
        {
            ubyte b = sub[i];
            if (b == NVT.IAC && (++i == sub.length || sub[i] != NVT.IAC))
                return;
            sub[length++] = b;
        }
        sub = sub[0 .. length];

        switch (sub[0])
        {
            case TelnetOptions.TERMINAL_TYPE:
                if (sub.length < 2)
                    break;
                if (sub[1] == 0x00) // IS: peer is telling us their terminal type
                {
                    _terminal_type.clear();
                    _terminal_type ~= cast(const(char)[])sub[2 .. $];
                    _terminal.terminal_type = _terminal_type[];
                    _terminal.features = cast(ClientFeatures)(map_terminal_features(_terminal.terminal_type) | ClientFeatures.crlf);
                    _terminal.pending_events |= TerminalEvents.features_changed;

                    version (TelnetDebug)
                        debug log.trace("Telnet: <-- TERMINAL-TYPE: ", _terminal.terminal_type);
                }
                else if (sub[1] == 0x01) // SEND: peer is asking for our terminal type
                    emit_ttype_is();
                break;

            case TelnetOptions.WINDOW_SIZE:
                if (sub.length == 5)
                {
                    _terminal.width = cast(uint)sub[1] << 8 | cast(uint)sub[2];
                    _terminal.height = cast(uint)sub[3] << 8 | cast(uint)sub[4];
                    _terminal.pending_events |= TerminalEvents.resized;
                }
                break;

            case TelnetOptions.CHARSET:
                // TODO: handle charset negotiation
                break;

            default:
                writeWarningf("Unsupported NVT subnegotiation: \\\\x{0, 02x}", cast(ubyte)sub[0]);
                break;
        }
    }

    void handle_option(NVT cmd, TelnetOptions opt)
    {
        NVT response;

        switch (cmd)
        {
            case NVT.WILL:
                bool activated = false;
                if (_client_state_req & (1UL << opt))
                {
                    if (!(_client_state & (1UL << opt)))
                        activated = true;
                    _client_state |= 1UL << opt;
                }
                else
                {
                    if (SupportedOptions & (1UL << opt))
                    {
                        _client_state |= 1UL << opt;
                        _client_state_req |= 1UL << opt;
                        activated = true;
                        response = NVT.DO;
                    }
                    else
                        response = NVT.DONT;
                }

                if (activated)
                {
                    // only the server side of TERMINAL_TYPE solicits the value
                    if (_role == TelnetRole.server && opt == TelnetOptions.TERMINAL_TYPE)
                    {
                        ubyte[6] t = [NVT.IAC, NVT.SB, TelnetOptions.TERMINAL_TYPE, 0x01, NVT.IAC, NVT.SE];
                        _inner.send_bytes(t);
                    }
                }

                version (TelnetDebug)
                    debug log.trace("Telnet: <-- WILL ", opt);
                break;

            case NVT.WONT:
                _client_state &= ~(1UL << opt);
                if (_client_state_req & (1UL << opt))
                {
                    _client_state_req ^= 1UL << opt;
                    response = NVT.DONT;
                }

                version (TelnetDebug)
                    debug log.trace("Telnet: <-- WON'T ", opt);
                break;

            case NVT.DO:
                if (_server_state & (1UL << opt))
                {
                    _server_state_req |= 1UL << opt;
                }
                else
                {
                    ulong supported = SupportedOptions;
                    // naked client streams have no terminal state to source
                    if (_role == TelnetRole.client && !_terminal_aware)
                        supported &= ~((1UL << TelnetOptions.TERMINAL_TYPE) | (1UL << TelnetOptions.WINDOW_SIZE));
                    if (supported & (1UL << opt))
                    {
                        _server_state |= 1UL << opt;
                        _server_state_req |= 1UL << opt;
                        response = NVT.WILL;
                    }
                    else
                        response = NVT.WONT;
                }

                version (TelnetDebug)
                    debug log.trace("Telnet: <-- DO ", opt);
                break;

            case NVT.DONT:
                _server_state &= ~(1UL << opt);
                _server_state_req &= ~(1UL << opt);
                response = NVT.WONT;

                version (TelnetDebug)
                    debug log.trace("Telnet: <-- DON'T ", opt);
                break;

            default:
                break;
        }

        if (response)
        {
            ubyte[3] t = [NVT.IAC, response, cast(ubyte)opt];
            _inner.send_bytes(t);

            debug version (TelnetDebug)
            {
                __gshared immutable string[4] responses = [ "WILL", "WON'T", "DO", "DON'T" ];
                log.trace("Telnet: --> ", responses[response - NVT.WILL], ' ', opt);
            }
        }
    }

    void will(TelnetOptions opt)
    {
        if (_server_state & (1UL << opt))
            return;
        _server_state |= 1UL << opt;

        ubyte[3] t = [NVT.IAC, NVT.WILL, cast(ubyte)opt];
        _inner.send_bytes(t[]);

        version (TelnetDebug)
            debug log.trace("Telnet: --> WILL ", opt);
    }

    void wont(TelnetOptions opt, bool force)
    {
        if ((_server_state & (1UL << opt)) || force)
        {
            ubyte[3] t = [NVT.IAC, NVT.WONT, cast(ubyte)opt];
            _inner.send_bytes(t[]);
        }
        _server_state &= ~(1UL << opt);

        version (TelnetDebug)
            debug log.trace("Telnet: --> WON'T ", opt);
    }

    void do_(TelnetOptions opt)
    {
        if (_client_state_req & (1UL << opt))
            return;
        _client_state_req |= 1UL << opt;

        ubyte[3] t = [NVT.IAC, NVT.DO, cast(ubyte)opt];
        _inner.send_bytes(t[]);

        version (TelnetDebug)
            debug log.trace("Telnet: --> DO ", opt);
    }

    void dont(TelnetOptions opt, bool force)
    {
        if ((_client_state_req & (1UL << opt)) || force)
        {
            ubyte[3] t = [NVT.IAC, NVT.DONT, cast(ubyte)opt];
            _inner.send_bytes(t[]);
        }
        _client_state_req &= ~(1UL << opt);

        version (TelnetDebug)
            debug log.trace("Telnet: --> DON'T ", opt);
    }

    void emit_naws()
    {
        // 16-bit big-endian width, height; payload bytes must IAC-escape 0xFF.
        ubyte[4] payload = [
            cast(ubyte)(_terminal.width  >> 8), cast(ubyte)(_terminal.width  & 0xff),
            cast(ubyte)(_terminal.height >> 8), cast(ubyte)(_terminal.height & 0xff),
        ];
        ubyte[14] t = void;
        size_t n = 0;
        t[n++] = NVT.IAC; t[n++] = NVT.SB; t[n++] = TelnetOptions.WINDOW_SIZE;
        foreach (b; payload)
        {
            t[n++] = b;
            if (b == 0xff)
                t[n++] = 0xff;
        }
        t[n++] = NVT.IAC; t[n++] = NVT.SE;
        _inner.send_bytes(t[0 .. n]);

        version (TelnetDebug)
            debug log.trace("Telnet: --> NAWS ", _terminal.width, 'x', _terminal.height);
    }

    void emit_ttype_is()
    {
        const(char)[] tt = _terminal.terminal_type.length ? _terminal.terminal_type : "UNKNOWN";

        ubyte[4] hdr = [NVT.IAC, NVT.SB, TelnetOptions.TERMINAL_TYPE, 0x00];
        ubyte[2] trl = [NVT.IAC, NVT.SE];
        _inner.send_bytes(hdr[], cast(const(ubyte)[])tt, trl[]);

        version (TelnetDebug)
            debug log.trace("Telnet: --> TERMINAL-TYPE IS ", tt);
    }
}


private:

enum ulong SupportedOptions = (1UL << TelnetOptions.ECHO) |
                              (1UL << TelnetOptions.SUPPRESS_GO_AHEAD) |
                              (1UL << TelnetOptions.TERMINAL_TYPE) |
                              (1UL << TelnetOptions.WINDOW_SIZE) |
                              (1UL << TelnetOptions.CHARSET);

ClientFeatures map_terminal_features(const(char)[] terminal_type)
{
    import urt.string.ascii : to_lower;

    // Normalize to lowercase for matching
    char[64] buf = void;
    size_t len = terminal_type.length < buf.length ? terminal_type.length : buf.length;
    foreach (i; 0 .. len)
        buf[i] = to_lower(terminal_type[i]);
    const(char)[] term = buf[0 .. len];

    // Match known terminal types (most specific first)
    if (term.length >= 5 && term[0..5] == "xterm")
        return ClientFeatures.xterm;
    if (term.length >= 5 && term[0..5] == "vt220")
        return ClientFeatures.ansi;
    if (term.length >= 5 && term[0..5] == "vt100")
        return ClientFeatures.vt100;
    if (term.length >= 4 && term[0..4] == "ansi")
        return ClientFeatures.ansi;
    if (term.length >= 5 && term[0..5] == "linux")
        return ClientFeatures.ansi;
    if (term.length >= 6 && term[0..6] == "screen")
        return ClientFeatures.xterm;
    if (term.length >= 4 && term[0..4] == "tmux")
        return ClientFeatures.xterm;
    if (term.length >= 4 && term[0..4] == "rxvt")
        return ClientFeatures.xterm;
    if (term.length >= 4 && term[0..4] == "dumb")
        return ClientFeatures.none;

    // Unknown - assume basic ANSI
    return ClientFeatures.ansi;
}

enum NVT : ubyte
{
    NONE = 0x00,
    SE   = 0xf0,
    NOP  = 0xf1,
    DM   = 0xf2,
    BRK  = 0xf3,
    IP   = 0xf4,
    AO   = 0xf5,
    AYT  = 0xf6,
    EC   = 0xf7,
    EL   = 0xf8,
    GA   = 0xf9,
    SB   = 0xfa,
    WILL = 0xfb,
    WONT = 0xfc,
    DO   = 0xfd,
    DONT = 0xfe,
    IAC  = 0xff
}


unittest
{
    import urt.mem : alloc, free;

    TelnetStream telnet = alloc!TelnetStream(CID(1));
    scope (exit) free(telnet);

    // a producer's page is escaped in place and stays within the grant, however many IACs it carries
    {
        static struct AllIac
        {
            Page* produce(ref const TxRequest req, out TxStatus status) nothrow @nogc
            {
                Page* page = alloc_tx_page(req, req.bytes, status);
                if (page)
                    (cast(ubyte[])page.data)[] = NVT.IAC;
                return page;
            }
        }
        AllIac producer;
        telnet.tx_handler(&producer.produce);
        TxRequest req = TxRequest(min_tx_request + 1, MonoTime(), 3, 5);
        TxStatus status;
        Page* page = telnet.provide_tx_page(req, status);
        assert(page && page.length == 2 * (req.bytes / 2) && page.headroom >= 3 && page.tailroom >= 5);
        foreach (b; cast(const(ubyte)[])page.data)
            assert(b == NVT.IAC);
        page_free(page);
        telnet.tx_handler(null);
    }

    // with no consumer the transport is paused and the delivery held; a returning consumer gets it whole, in order
    {
        static class Transport : Stream
        {
        nothrow @nogc:
            ~this() {}
            enum type_name = "telnet-test-transport";
            this(CID id, ObjectFlags flags = ObjectFlags.none)
            {
                super(collection_type_info!Transport, id, flags);
            }
            void feed(const(char)[] text)
            {
                incoming(text, MonoTime());
            }
        }
        static struct Consumer
        {
            Array!char text;
            void recv(Stream, const(void)[] data, MonoTime) nothrow @nogc
            {
                text ~= cast(const(char)[])data;
            }
        }

        Transport transport = Collection!Transport().create("telnet-test-transport");
        scope (exit)
        {
            transport.destroy();
            Collection!Stream().update_all();
        }
        TelnetStream filter = alloc!TelnetStream(CID(2));
        scope (exit) free(filter);
        filter._inner = transport;
        filter._subscribed = true;
        transport.rx_handler(&filter.inner_rx);

        transport.feed("hello \xFF\xF1world");
        assert(transport.rx_handler is null && filter._tail[] == cast(const(ubyte)[])"hello \xFF\xF1world");

        // the hook schedules the resume on the application; the test takes the timer's place
        Consumer consumer;
        filter._subscribed = false;
        filter.rx_handler(&consumer.recv);
        filter._subscribed = true;
        assert(consumer.text.empty);
        filter.resume_rx(MonoTime());
        assert(consumer.text[] == "hello world" && transport.rx_handler is &filter.inner_rx);

        transport.feed("more");
        assert(consumer.text[] == "hello worldmore");
        consumer.text.clear();

        transport.feed("\xFF\xFA\x1F\x00\x64");
        transport.feed("\x00\x1E\xFF\xF0!");
        assert(filter._terminal.width == 100 && filter._terminal.height == 30);
        assert(consumer.text[] == "!");

        char[3 + 100] unfinished = 'x';
        unfinished[0 .. 3] = "\xFF\xFA\x1F";
        transport.feed(unfinished[0 .. 40]);
        assert(filter._tail.length == 40);
        transport.feed(unfinished[40 .. $]);
        assert(filter._tail.empty);
        transport.feed("junk\xFF\xFF\xF0junk\xFF");
        assert(filter._tail[] == cast(const(ubyte)[])"\xFF" && consumer.text[] == "!");
        transport.feed("\xF0after");
        assert(filter._tail.empty && consumer.text[] == "!after");

        char[4 + 70 + 3] complete = 'x';
        complete[0 .. 4] = "\xFF\xFA\x18\x00";
        complete[$ - 3 .. $] = "\xFF\xF0?";
        transport.feed(complete[]);
        assert(filter._terminal.terminal_type.empty && consumer.text[] == "!after?");
        filter.release_rx_handler(&consumer.recv);
        transport.feed("later");
        assert(transport.rx_handler is null && filter._tail[] == cast(const(ubyte)[])"later");
        filter._subscribed = false;
    }

    // a page held on its way to the transport counts against the transport's room
    {
        static class Line : Stream
        {
        nothrow @nogc:
            ~this() {}
            enum type_name = "telnet-test-line";
            this(CID id, ObjectFlags flags = ObjectFlags.none)
            {
                super(collection_type_info!Line, id, flags);
            }
            override size_t tx_request() const
                => room;
            override ptrdiff_t transmit(const(void)[] data)
            {
                output ~= cast(const(ubyte)[])data;
                return data.length;
            }
            size_t room;
            Array!ubyte output;
        }

        Line line = Collection!Line().create("telnet-test-line");
        scope (exit)
        {
            line.destroy();
            Collection!Stream().update_all();
        }
        TelnetStream filter = alloc!TelnetStream(CID(3));
        scope (exit) free(filter);
        filter._inner = line;
        line.room = 100;
        assert(filter.tx_request == 100);
        filter.queue_tx_page(page_alloc(200));
        assert(filter.tx_queued == 200 && filter.tx_request == 0, "held pages fill the room");
        immutable size_t one = filter.tx_held;
        line.room = 0;
        Page* sparse = page_alloc(max_tx_page);
        sparse.length = 70;
        filter.queue_tx_page(sparse);
        line.room = 4000;
        assert(filter.tx_queued == 270 && filter.tx_request == 4000 - one - sparse.capacity, "a held page counts as the memory it occupies");
        line.room = 1000;
        TxStatus status;
        while (Page* page = filter.provide_tx_page(TxRequest(1000, MonoTime()), status))
            page_free(page);
        assert(filter.tx_queued == 0 && filter.tx_request == 1000);
        line.release_tx_handler(&filter.provide_tx_page);

        line.output.clear();
        filter._terminal.width = 255;
        filter._terminal.height = 24;
        filter.emit_naws();
        assert(line.output[] == cast(const(ubyte)[])"\xFF\xFA\x1F\x00\xFF\xFF\x00\x18\xFF\xF0");

        static struct Consumer
        {
            void recv(Stream, const(void)[] data, MonoTime) nothrow @nogc
            {
                assert(data.length == 0);
            }
        }
        Consumer consumer;
        telnet.rx_handler(&consumer.recv);
        scope (exit) telnet.release_rx_handler(&consumer.recv);
        telnet.inner_rx(line, line.output[0 .. 5], MonoTime());
        telnet.inner_rx(line, line.output[5 .. $], MonoTime());
        assert(telnet._terminal.width == 255 && telnet._terminal.height == 24);
        assert(telnet._terminal.pending_events & TerminalEvents.resized);

        line.output.clear();
        filter._terminal.height = 0xF018;
        filter.emit_naws();
        telnet.inner_rx(line, line.output[], MonoTime());
        assert(telnet._terminal.width == 255 && telnet._terminal.height == 0xF018);
    }
}
