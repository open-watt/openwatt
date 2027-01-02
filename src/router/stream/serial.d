module router.stream.serial;

import urt.array;
import urt.driver.uart;
import urt.lifetime;
import urt.log;
import urt.mem;
import urt.mem.pagepool;
import urt.result;
import urt.string;
import urt.string.format;
import urt.time;

import manager;
import manager.collection;
import manager.console.session;
import manager.plugin;

import router.port;
public import router.stream;

public import urt.driver.uart : FlowControl, Parity, StopBits, UartLines;

nothrow @nogc:


final class SerialStream : Stream
{
    static if (uart_has_pin_select)
        alias Pins = AliasSeq!(Elem!("tx-gpio", byte, Default!(-1), OnChange!restart),
                               Elem!("rx-gpio", byte, Default!(-1), OnChange!restart),
                               Elem!("rts-gpio", byte, Default!(-1), OnChange!restart),
                               Elem!("cts-gpio", byte, Default!(-1), OnChange!restart));
    else
        alias Pins = AliasSeq!();

    static if (uart_has_rs485)
        alias Rs485 = AliasSeq!(Elem!("de-gpio", byte, Default!(-1), OnChange!restart));
    else
        alias Rs485 = AliasSeq!();

    static if (uart_reports_rx_gap)
        alias RxGap = AliasSeq!(Elem!("rx-gap", float, Default!3.5f, Min!0.1f, Max!25.5f, OnChange!reconfigure),
                                Prop!("actual-rx-gap", actual_rx_gap, null, "d"));
    else
        alias RxGap = AliasSeq!();

    alias Properties = AliasSeq!(Prop!("device", device),
                                 Elem!("baud-rate", uint, Default!9600, Min!1, OnChange!reconfigure),
                                 Elem!("data-bits", ubyte, Default!8, Min!5, Max!8, Check!data_bits_check, OnChange!reconfigure),
                                 Elem!("parity", Parity, Default!(Parity.none), Check!parity_check, OnChange!reconfigure),
                                 Elem!("stop-bits", StopBits, Default!(StopBits.one), Check!stop_bits_check, OnChange!reconfigure),
                                 Elem!("flow-control", FlowControl, Default!(FlowControl.none), Check!flow_control_check, OnChange!reconfigure),
                                 Pins, Rs485,
                                 Elem!("rx-latency", Duration, Default!(usecs(350)), Check!rx_latency_check, OnChange!reconfigure),
                                 Prop!("actual-rx-latency", actual_rx_latency, null, "d"),
                                 RxGap);
nothrow @nogc:

    ~this() {}

    enum type_name = "serial";
    enum path = "/stream/serial";

    this(CID id, ObjectFlags flags = ObjectFlags.none, StreamOptions options = StreamOptions.none)
    {
        super(collection_type_info!SerialStream, id, flags, options);
    }

    // Properties...

    // Any name the platform knows the port by; a host's device may come and go, so it is looked up when the port opens.
    final String device() const pure
        => _device;
    final StringResult device(String value)
    {
        if (!value)
            return StringResult("device cannot be empty");
        if (_device == value)
            return StringResult.success;
        _device = value.move;
        mark_set!(typeof(this), "device");
        restart();
        return StringResult.success;
    }

    enum uint tx_depth_ms = 100;    // line time the queue holds ahead of the wire

    final uint baud_rate() const
        => prop_read!(SerialStream, "baud-rate");
    final void baud_rate(uint value)
        => prop_write!(SerialStream, "baud-rate")(value);

    final ubyte data_bits() const
        => prop_read!(SerialStream, "data-bits");
    final void data_bits(ubyte value)
        => prop_write!(SerialStream, "data-bits")(value);

    final Parity parity() const
        => prop_read!(SerialStream, "parity");
    final void parity(Parity value)
        => prop_write!(SerialStream, "parity")(value);

    final StopBits stop_bits() const
        => prop_read!(SerialStream, "stop-bits");
    final void stop_bits(StopBits value)
        => prop_write!(SerialStream, "stop-bits")(value);

    final FlowControl flow_control() const
        => prop_read!(SerialStream, "flow-control");
    final void flow_control(FlowControl value)
        => prop_write!(SerialStream, "flow-control")(value);

    // What the port runs with once its hardware has clamped the request; zero while it is closed.
    final Duration actual_rx_latency() const
        => usecs(uart_rx_timing(_uart).latency_us);

    final float actual_rx_gap() const
        => uart_rx_timing(_uart).gap / 10.0f;

    static const(char)[] data_bits_check(ref ubyte value)
        => (uart_data_bits >> value) & 1 ? null : "the UART does not take that many data bits";
    static const(char)[] parity_check(ref Parity value)
        => (uart_parities >> value) & 1 ? null : "the UART does not support that parity";
    static const(char)[] stop_bits_check(ref StopBits value)
        => (uart_stop_bits >> value) & 1 ? null : "the UART does not support that many stop bits";
    static const(char)[] flow_control_check(ref FlowControl value)
        => (uart_flow_controls >> value) & 1 ? null : "the UART does not support that flow control";
    static const(char)[] rx_latency_check(ref Duration value)
        => value > Duration.zero && value <= usecs(uint.max) ? null : "rx-latency must be positive";

    // An open port takes new settings in place, so a peer watching its modem lines sees no reopen; a frame the change
    // ended goes up at once.
    void reconfigure()
    {
        if (!running)
            return;
        if (!uart_reconfigure(_uart, uart_config()))
            return restart();
        deliver(getTime());
    }

    // API...

    // a UART signals one bit per baud, so the configured baud is the wire rate outright
    final override ulong tx_link_speed() const
        => baud_rate;
    final override ulong rx_link_speed() const
        => baud_rate;

    final override bool validate() const
        => !_device.empty;

    override CompletionStatus startup()
    {
        immutable ubyte port = uart_find(_device[]);
        immutable uint slot = uart_slot(port);
        if (slot >= num_uarts)
        {
            log.error("no serial device ", _device);
            return CompletionStatus.error;
        }
        if (_streams[slot] !is null && _streams[slot] !is this)
        {
            log.error("serial device ", _device, " is already in use");
            return CompletionStatus.error;
        }
        import urt.atomic : atomicStore, MemoryOrder;
        atomicStore!(MemoryOrder.relaxed)(_events, 0u);
        _streams[slot] = this;
        immutable cfg = uart_config();
        if (!uart_open(_uart, port, cfg, &rx_ready, &tx_ready))
        {
            _streams[slot] = null;
            log.error("failed to open serial device ", _device);
            return CompletionStatus.error;
        }
        return CompletionStatus.complete;
    }

    // a graceful stop lets the line drain first, until the deadline; a failed one closes at once
    override CompletionStatus shutdown()
    {
        if (_uart.is_open)
        {
            if (!(_state & _fail) && !uart_tx_done(_uart))
            {
                if (_drain_deadline == MonoTime())
                    _drain_deadline = getTime() + drain_limit;
                if (getTime() < _drain_deadline)
                    return CompletionStatus.continue_;
                log.warning("closing before the line drained; what it still held is dropped");
            }
            _drain_deadline = MonoTime();
            immutable uint slot = uart_slot(_uart.port);
            uart_close(_uart);
            if (slot < num_uarts && _streams[slot] is this)
                _streams[slot] = null;
        }
        import urt.atomic : atomicStore, MemoryOrder;
        atomicStore!(MemoryOrder.release)(_events, 0u);
        return CompletionStatus.complete;
    }

    // the driver takes each page and frees it once sent, up to tx_depth_ms of line time in flight
    override size_t tx_request() const
    {
        immutable size_t queued = uart_tx_queued(_uart);
        immutable size_t watermark = tx_watermark();
        return running && queued < watermark ? watermark - queued : 0;
    }

    override bool tx_line_idle() const
        => uart_tx_queued(_uart) == 0;

    // 8N1 carries a byte per ten baud; the floor keeps a slow line pulling
    final size_t tx_watermark() const
    {
        immutable size_t depth = baud_rate / 10 * tx_depth_ms / 1000;
        return depth > min_tx_request ? depth : min_tx_request;
    }

    override void queue_tx_page(Page* page)
    {
        for (Page* p = page; p; p = p.next)
            sent(p.data);
        if (!running || !uart_send(_uart, page))
            free_tx_chain(page);
    }

    // Drives a modem line by hand, for devices with reset wired to RTS or DTR; a line flow control owns is refused.
    final bool set_rts(bool asserted)
        => uart_set_line(_uart, UartLine.rts, asserted);
    final bool set_dtr(bool asserted)
        => uart_set_line(_uart, UartLine.dtr, asserted);

    final UartLines modem_lines()
        => uart_lines(_uart);

    final UartCounters counters()
        => uart_counters(_uart);

private:
    enum UartEvent : uint
    {
        rx = 1,
        tx = 2,
    }

    enum Duration drain_limit = 3.seconds;

    Uart _uart;
    MonoTime _drain_deadline;
    shared uint _events;    // UartEvent bits raised by the callbacks, taken by the sweep
    String _device;

    __gshared SerialStream[num_uarts] _streams;
    __gshared ubyte _doorbell;

    UartConfig uart_config() const
    {
        UartConfig cfg;
        static if (__traits(hasMember, UartConfig, "rx_headroom"))
        {
            import router.iface.packet : Packet;
            // Tagged Ethernet, OpenWatt and Modbus need 29 bytes. Keep the payload aligned.
            cfg.rx_headroom = Packet.sizeof + 32;
        }
        cfg.baud_rate = baud_rate;
        cfg.data_bits = data_bits;
        cfg.stop_bits = stop_bits;
        cfg.parity = parity;
        cfg.flow_control = flow_control;
        cfg.rx_latency_us = cast(uint)prop_read!(SerialStream, "rx-latency").as!"usecs";
        static if (uart_reports_rx_gap)
            cfg.rx_gap = cast(ubyte)(prop_read!(SerialStream, "rx-gap") * 10 + 0.5f);
        static if (uart_has_pin_select)
        {
            static foreach (pin; [ "tx", "rx", "rts", "cts" ])
            {{
                immutable byte gpio = prop_read!(SerialStream, pin ~ "-gpio");
                if (gpio >= 0)
                    mixin("cfg." ~ pin ~ "_gpio") = cast(ubyte)gpio;
            }}
        }
        static if (uart_has_rs485)
        {
            immutable byte de = prop_read!(SerialStream, "de-gpio");
            if (de >= 0)
            {
                cfg.rs485.enabled = true;
                cfg.rs485.de_gpio = cast(ubyte)de;
            }
        }
        return cfg;
    }

    // Each frame goes up whole, dated by when its last byte arrived; a frame still arriving goes up as it stands, dated
    // now.
    void deliver(MonoTime now)
    {
        static if (has_rx_pages)
            deliver_pages(uart_rx_take(_uart), now);
        else
        {
            Page* chain = uart_rx_take(_uart);
            deliver_bytes(chain, now);
            free_tx_chain(chain);
        }
    }

    void deliver_bytes(Page* chain, MonoTime now)
    {
        UartBurst burst;
        for (UartBursts bursts = UartBursts(chain); bursts.next(burst); )
        {
            immutable MonoTime time = burst.end ? burst.end : now;
            for (size_t at = 0; at < burst.length; )
            {
                const(void)[] span = page_chain_span(chain, burst.offset + at, burst.length - at);
                incoming(span, time);
                at += span.length;
            }
        }
    }

    static if (has_rx_pages)
    void deliver_pages(Page* chain, MonoTime now)
    {
        UartBursts bursts = UartBursts(chain);
        UartBurst burst;
        size_t offset;
        bool more = bursts.next(burst);
        while (more)
        {
            immutable MonoTime time = burst.end ? burst.end : now;
            size_t left = burst.length;
            // Advance past the current tag before the receiver can free or relink its page.
            do more = bursts.next(burst); while (more && !burst.length);
            while (left)
            {
                Page* page = chain;
                size_t n = page.length - offset;
                if (n > left)
                    n = left;
                left -= n;
                if (offset + n < page.length)
                {
                    incoming(page.data[offset .. offset + n], time);
                    offset += n;
                    break;
                }
                chain = page.next;
                page.next = null;
                if (offset == 0)
                {
                    // The iterator has consumed the timestamps. Their space can now hold a trailer.
                    page.capacity = cast(ushort)(Page.sizeof + page_payload_size(page_category(page)));
                    incoming_page(page, time);
                }
                else
                {
                    incoming(page.data[offset .. $], time);
                    page_free(page);
                    offset = 0;
                }
            }
        }
        free_tx_chain(chain);
    }

    void uart_event(uint events, MonoTime when)
    {
        if (!_uart.is_open || !running)
            return;
        if (events & UartEvent.rx)
        {
            if (uart_check_errors(_uart) & UartError.lost)
                return restart();
            deliver(when);
        }
        if (events & UartEvent.tx)
            invite_tx();
    }

    static bool rx_ready(Uart uart, UartCallbackContext context)
        => raise(uart, UartEvent.rx, context);

    static bool tx_ready(Uart uart, UartCallbackContext context)
        => raise(uart, UartEvent.tx, context);

    // From the UART's interrupt, or a host's I/O thread: the bits gather until the sweep takes them.
    static bool raise(Uart uart, uint event, UartCallbackContext context)
    {
        immutable uint slot = uart_slot(uart.port);
        if (slot >= num_uarts)
            return false;
        SerialStream instance = _streams[slot];
        if (instance is null)
            return false;

        import urt.atomic : atomicLoad, cas, MemoryOrder;
        uint pending;
        do
            pending = atomicLoad!(MemoryOrder.acquire)(instance._events);
        while (!cas(&instance._events, pending, pending | event));
        if (pending)
            return false;   // the ring already pending takes this event too
        if (context == UartCallbackContext.interrupt)
            return ring_from_isr(_doorbell);
        ring(_doorbell);
        return false;
    }

    static void sweep(MonoTime when)
    {
        import urt.atomic : atomicExchange, MemoryOrder;
        foreach (stream; _streams)
        {
            if (stream is null)
                continue;
            uint events = atomicExchange!(MemoryOrder.acq_rel)(&stream._events, 0u);
            if (events)
                stream.uart_event(events, when);
        }
    }
}


unittest
{
    struct Receiver
    {
        Page* first;
        Page* second;
        uint pages, spans;

        void bytes(Stream source, const(void)[] data, MonoTime time) nothrow @nogc
        {
            ++spans;
            assert(data.length == 3);
        }

        void take(Stream source, Page* page, MonoTime time) nothrow @nogc
        {
            assert(page is (pages ? second : first) && !page.next);
            ++pages;
            page_free(page);
        }
    }

    SerialStream stream = alloc!SerialStream(CID(1));
    scope(exit) free(stream);
    Receiver receiver;
    receiver.first = page_alloc(3);
    receiver.second = page_alloc(3);
    receiver.first.next = receiver.second;
    stream.rx_handler(&receiver.bytes, &receiver.take);
    stream.deliver_pages(receiver.first, getTime());
    assert(receiver.pages == 2 && !receiver.spans);
    stream.rx_handler(&receiver.bytes);
    stream.deliver_pages(page_alloc(3), getTime());
    assert(receiver.pages == 2 && receiver.spans == 1);
    stream.release_rx_handler(&receiver.bytes);
    stream.deliver_pages(page_alloc(3), getTime());
    assert(receiver.pages == 2 && receiver.spans == 1);
}


struct SerialStreamModule
{
    mixin DeclareStaticModule!"stream.serial";
    static __gshared SerialStreamModule module_state;
nothrow @nogc:

    void init()
    {
        g_app.register_enum!StopBits();
        g_app.register_enum!Parity();
        g_app.register_enum!FlowControl();

        g_app.console.register_collection!SerialStream();
        SerialStream._doorbell = register_doorbell(&SerialStream.sweep, EventPriority.bulk);
        g_app.console.register_command!(serial_lines, "lines")("/stream/serial", &this);
        g_app.console.register_command!(serial_devices, "devices")("/stream/serial", &this);
        version (Embedded) {} else
            sync_ports(getTime());
    }

    // /stream/serial/lines <name> - live modem-line state and line counters; the observability layer for flow-control
    // experiments.
    void serial_lines(Session session, const(char)[] name)
    {
        SerialStream s = Collection!SerialStream().get(name);
        if (!s)
        {
            session.write_line(tconcat("no such serial stream: ", name));
            return;
        }

        UartLines l = s.modem_lines();
        if (!l.valid)
            session.write_line(tconcat("'", name, "': port not open or line query unsupported"));
        else if (l.outputs_valid)
            session.write_line(tconcat("'", name, "': RTS=", cast(int)l.rts, " DTR=", cast(int)l.dtr,
                                       "  <-  CTS=", cast(int)l.cts, " DSR=", cast(int)l.dsr, " DCD=", cast(int)l.dcd, " RI=", cast(int)l.ri));
        else
            session.write_line(tconcat("'", name, "': CTS=", cast(int)l.cts, " DSR=", cast(int)l.dsr,
                                       " DCD=", cast(int)l.dcd, " RI=", cast(int)l.ri, " (outputs not readable on this platform)"));

        UartCounters c = s.counters();
        session.write_line(tconcat("counters: rx=", c.rx_bytes, " tx=", c.tx_bytes, " frame=", c.framing,
                                   " parity=", c.parity, " overrun=", c.overrun, " noise=", c.noise, " brk=", c.breaks));
    }

    void serial_devices(Session session)
    {
        uint cursor, count;
        UartPortInfo info;
        while (uart_enumerate(cursor, info))
        {
            session.write_line(info.name, info.description.length ? tconcat("  (", info.description, ")") : "");
            ++count;
        }
        if (count == 0)
            session.write_line("No serial devices found");
    }

private:
    version (Embedded) {} else
    {
        version (Windows)
            enum id_prefix = "windows:serial:";
        else
            enum id_prefix = "linux:serial:";

        // One registry entry per device the platform enumerates, with what it can say of the hardware behind it.
        void sync_ports(MonoTime now)
        {
            g_app.schedule(now + 2.seconds, &sync_ports);
            Array!String seen;
            uint cursor;
            UartPortInfo info;
            while (uart_enumerate(cursor, info))
            {
                size_t slash;
                foreach (i, c; info.name)
                {
                    if (c == '/' || c == '\\')
                        slash = i + 1;
                }
                auto id = tconcat(id_prefix, info.name);
                PortUsb usb = PortUsb(info.usb_vid, info.usb_pid, info.manufacturer, info.product, info.serial);
                port_add(PortKind.serial, id, info.name[slash .. $], info.name, ModuleName, info.description,
                         info.removable ? PortFlags.removable : PortFlags.none, usb);
                seen ~= id.make_string();
            }

            Array!String gone;
            foreach (ref p; port_list())
            {
                if (p.kind != PortKind.serial || p.driver[] != ModuleName)
                    continue;
                bool still_there;
                foreach (ref id; seen[])
                    still_there |= p.id[] == id[];
                if (!still_there)
                    gone ~= p.id;
            }
            foreach (ref id; gone[])
                port_remove(PortKind.serial, id[]);
        }
    }
}


unittest
{
    import urt.mem.pagepool : page_category, page_payload_size;
    static struct Receiver
    {
        ubyte[64] got;
        size_t length;
        uint pages, spans;
    nothrow @nogc:
        void bytes(Stream, const(void)[] data, MonoTime)
        {
            ++spans;
            add(data);
        }
        void take(Stream, Page* page, MonoTime)
        {
            ++pages;
            assert(!page.next);
            assert(page.capacity == Page.sizeof + page_payload_size(page_category(page)));
            add(page.data);
            (cast(ubyte[])page.data)[] = 0xEE;
            page_free(page);
        }
        void add(const(void)[] data)
        {
            got[length .. length + data.length] = cast(const(ubyte)[])data;
            length += data.length;
        }
    }

    // UART timestamps are stored backwards from the end of each page.
    static Page* make(uint length, ubyte first, scope const(uint)[] ends...)
    {
        Page* page = page_alloc(length, 1, 0, 64);
        foreach (i, ref b; cast(ubyte[])page.data)
            b = cast(ubyte)(first + i);
        size_t cap = Page.sizeof + page_payload_size(page_category(page));
        page.capacity = cast(ushort)(cap - 8 * ends.length);
        foreach (i, e; ends)
            (cast(ulong*)(cast(ubyte*)page + cap))[-1 - cast(int)i] = (ulong(100 + first + e) << 16) | e;
        return page;
    }
    SerialStream stream = alloc!SerialStream(CID(1));
    scope(exit) free(stream);
    void run(Page* a, Page* b, Page* c, uint total, uint pages, uint spans)
    {
        Receiver r;
        a.next = b;
        if (b)
            b.next = c;
        stream.rx_handler(&r.bytes, &r.take);
        MonoTime now = getTime();
        stream.deliver_bytes(a, now);
        assert(!r.pages && r.spans == pages + spans && r.length == total);
        foreach (i; 0 .. total)
            assert(r.got[i] == i + 1);
        r = Receiver.init;
        stream.deliver_pages(a, now);
        assert(r.length == total);
        foreach (i; 0 .. total)
            assert(r.got[i] == i + 1);
        assert(r.pages == pages && r.spans == spans);
        stream.release_rx_handler(&r.bytes);
    }
    run(make(8, 1, 8), null, null, 8, 1, 0);                              // one frame, one page
    run(make(8, 1, 3, 8), null, null, 8, 0, 2);                           // two frames on a page
    run(make(8, 1), make(4, 9, 0, 4), null, 12, 2, 0);                    // tag opens the next page
    run(make(8, 1, 3), make(4, 9, 2), make(2, 13, 2), 14, 1, 4);          // frames across pages
    run(make(8, 1, 8), make(4, 9), null, 12, 2, 0);                       // the last frame still arriving
    run(make(8, 1, 0, 8, 8), make(1, 9, 1), null, 9, 2, 0);               // empty frames
}
