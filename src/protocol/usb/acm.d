module protocol.usb.acm;

version (usb):

import urt.array;
import urt.driver.usb;
import urt.mem.pagepool : PageWaiter, page_free_generation, page_unwait, page_wait;
import urt.mem.temp : tconcat;
import urt.meta : AliasSeq;
import urt.string;
import urt.time;

import manager;
import manager.base;
import manager.collection;

import router.iface;
import router.iface.packet;
import router.stream;

import protocol.usb.iface;
import protocol.usb.packet;

nothrow @nogc:


static if (num_usb > 0):

// A CDC ACM serial function on a peer of a host port; the port creates it when the peer is configured and destroys
// it when the peer goes.
final class UsbAcmStream : Stream
{
    alias Properties = AliasSeq!(Prop!("usb", usb));
nothrow @nogc:

    ~this() {}

    enum type_name = "usb-acm";
    enum path = "/stream/usb-acm";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!UsbAcmStream, id, flags);
    }

    final inout(USBInterface) usb() inout pure
        => _usb;

    // Creates a stream for each ACM function in the peer's active configuration.
    static void bind(USBInterface port, UsbPeer peer, ref Array!ActiveObject functions)
    {
        const(ubyte)[] config = usb_config_descriptor(peer);
        int comm = -1;
        for (UsbDescriptors d = UsbDescriptors(config); !d.empty; d.popFront())
        {
            const(ubyte)[] b = d.front;
            if (d.type == UsbDescriptorType.interface_ && b.length >= 9)
                comm = b[3] == 0 && b[5] == UsbClass.cdc && b[6] == cdc_acm ? b[2] : -1;
            else if (comm >= 0 && d.type == UsbDescriptorType.cs_interface && b.length >= 5 && b[2] == cdc_union)
            {
                UsbAcmStream s = Collection!UsbAcmStream().alloc(tconcat(port.name[], ".acm", comm), ObjectFlags.dynamic);
                if (!s)
                    continue;
                s._usb = port;
                s._peer = peer;
                s._comm = cast(ubyte)comm;
                s._data = b[4];
                find_bulk(config, s._data, s._ep_rx, s._ep_tx);
                Collection!UsbAcmStream().add(s);
                functions ~= s;
                comm = -1;
            }
        }
    }

protected:
    override bool validate() const
        => _usb !is null && _ep_rx && _ep_tx;

    override CompletionStatus startup()
    {
        if (!_usb.running)
            return CompletionStatus.continue_;
        if (usb_claim_interface(_peer, _comm, 0).failed || usb_claim_interface(_peer, _data, 0).failed)
            return CompletionStatus.error;
        _usb.subscribe(&on_packet, PacketFilter(type: PacketType.usb, direction: PacketDirection.incoming));
        _subscribed = true;
        if (!set_line_state(acm_dtr | acm_rts))
            return CompletionStatus.error;
        arm_rx();
        return CompletionStatus.complete;
    }

    // Releasing the interfaces completes the transfers in flight, while the stream is still there to be told.
    override CompletionStatus shutdown()
    {
        usb_release_interface(_peer, _data);
        usb_release_interface(_peer, _comm);
        if (_subscribed)
        {
            _usb.unsubscribe(&on_packet);
            _subscribed = false;
        }
        page_unwait(&_page_waiter);
        return super.shutdown();
    }

    override ptrdiff_t transmit(const(void)[] data)
    {
        if (_tx_in_flight >= tx_depth)
            return 0;
        size_t n = data.length < max_transfer ? data.length : max_transfer;
        Packet* p = take_packet(usb_port_info(_peer.port), n);
        if (!p)
            return 0;
        p.payload[] = data[0 .. n];
        ref UsbFrame f = p.hdr!UsbFrame();
        f.peer = _peer;
        f.endpoint = _ep_tx;
        f.zero_packet = true;
        ++_tx_in_flight;
        return _usb.forward(p, &tx_done) < 0 ? -1 : n;
    }

    override Duration tx_retry_interval() const
        => Duration.zero;

private:
    enum ubyte cdc_acm = 0x02;
    enum ubyte cdc_union = 0x06;
    enum ubyte cdc_set_control_line_state = 0x22;
    enum ushort acm_dtr = 1, acm_rts = 2;
    enum ubyte rx_depth = 2, tx_depth = 2;
    enum size_t rx_size = 512, max_transfer = 1024;

    USBInterface _usb;
    UsbPeer _peer;
    ubyte _comm, _data;
    ubyte _ep_rx, _ep_tx;
    ubyte _rx_armed, _tx_in_flight;
    bool _subscribed;
    PageWaiter _page_waiter;
    version (unittest)
        bool _starved;
    else
        enum _starved = false;

    // null with a wake queued when the pool is empty
    Packet* take_packet(ref const UsbPortInfo info, size_t size)
    {
        while (true)
        {
            uint generation = page_free_generation();
            Packet* p = _starved ? null : alloc_usb_packet(info, size);
            if (p)
                return p;
            _page_waiter.wake = &page_freed;
            if (page_wait(&_page_waiter, generation))
                return null;
        }
    }

    void page_freed()
    {
        if (!running)
            return;
        arm_rx();
        drain_tx();
    }

    bool set_line_state(ushort lines)
    {
        Packet* p = alloc_usb_packet(usb_port_info(_peer.port), 0);
        if (!p)
            return false;
        ref UsbFrame f = p.hdr!UsbFrame();
        f.setup = UsbSetup(UsbRequestType.class_ | UsbRequestType.interface_, cdc_set_control_line_state, lines, _comm, 0);
        f.peer = _peer;
        _usb.forward(p);
        return true;
    }

    void arm_rx()
    {
        UsbPortInfo info = usb_port_info(_peer.port);
        while (_rx_armed < rx_depth)
        {
            Packet* p = take_packet(info, rx_size);
            if (!p)
                return;
            ref UsbFrame f = p.hdr!UsbFrame();
            f.peer = _peer;
            f.endpoint = _ep_rx;
            ++_rx_armed;
            if (_usb.forward(p, &rx_done) < 0)
                return;
        }
    }

    void on_packet(const(Packet)* p, BaseInterface, PacketDirection, void*)
    {
        ref const UsbFrame f = p.hdr!UsbFrame();
        if (f.endpoint != _ep_rx || f.peer != _peer || f.status != UsbTransfer.Status.complete)
            return;
        incoming(p.data, getTime());
        if (running)
            arm_rx();
    }

    // The callbacks report every transfer, one that forward() refuses included, so they alone keep the counts.
    void rx_done(int, MessageState state)
    {
        --_rx_armed;
        transfer_failed(state);
    }

    void tx_done(int, MessageState state)
    {
        --_tx_in_flight;
        if (!transfer_failed(state) && running)
            drain_tx();
    }

    bool transfer_failed(MessageState state)
    {
        if (state == MessageState.complete)
            return false;
        if (running && state != MessageState.aborted && state != MessageState.delivery_failed)
            fail_line();
        return true;
    }

    static void find_bulk(const(ubyte)[] config, ubyte interface_, ref ubyte ep_in, ref ubyte ep_out)
    {
        bool selected;
        for (UsbDescriptors d = UsbDescriptors(config); !d.empty; d.popFront())
        {
            const(ubyte)[] b = d.front;
            if (d.type == UsbDescriptorType.interface_ && b.length >= 9)
                selected = b[2] == interface_ && b[3] == 0;
            else if (selected && d.type == UsbDescriptorType.endpoint && b.length >= 7 && (b[3] & 3) == UsbTransferType.bulk)
                (b[2] & usb_dir_in ? ep_in : ep_out) = b[2];
        }
    }
}


unittest
{
    static if (is(typeof(loopback_host)))
    {
        import urt.mem.pagepool : page_alloc, page_free, page_pool_wake, Page;
        import manager.expression : NamedArgument;

        // an ACM gadget driven through urt directly, echoing each OUT back on its bulk IN
        static immutable ubyte[67] config = [ 9, 2, 67, 0, 2, 1, 0, 0x80, 50,
                                              9, 4, 0, 0, 1, UsbClass.cdc, 0x02, 0x01, 0,
                                              5, 0x24, 0x00, 0x10, 0x01,
                                              5, 0x24, 0x01, 0x00, 1,
                                              4, 0x24, 0x02, 0x02,
                                              5, 0x24, 0x06, 0, 1,
                                              7, 5, 0x83, 3, 8, 0, 16,
                                              9, 4, 1, 0, 2, UsbClass.cdc_data, 0, 0, 0,
                                              7, 5, 0x81, 2, 64, 0, 0,
                                              7, 5, 0x02, 2, 64, 0, 0 ];
        static immutable ubyte[18] device = [ 18, 1, 0x00, 0x02, 0xEF, 0x02, 0x01, 64, 0x09, 0x12, 0x02, 0x00, 0x00, 0x01, 0, 0, 0, 1 ];
        static immutable const(ubyte)[][1] configs = [ config[] ];

        static struct Gadget
        {
            UsbPeer host;
            UsbTransfer rx;
            UsbTransfer[8] tx;
            ushort line_state;
            ubyte next_tx;
        }
        __gshared Gadget g;

        static void echo(ref UsbTransfer x) nothrow @nogc
        {
            if (x.status != UsbTransfer.Status.complete)
                return;
            UsbTransfer* t = &g.tx[g.next_tx++ % g.tx.length];
            if (t.page)
                page_free(t.page);
            *t = UsbTransfer();
            t.endpoint = usb_dir_in | 1;
            t.zero_packet = true;
            t.page = page_alloc(x.page.length);
            t.page.data[] = x.page.data;
            usb_submit(g.host, *t);
            x.page.length = 64;
            usb_submit(g.host, x);
        }

        static void on_event(void*, UsbEvent event, ref const UsbEventInfo info) nothrow @nogc
        {
            if (event == UsbEvent.connected)
                g.host = info.peer;
            else if (event == UsbEvent.configured && info.configuration)
            {
                g.rx = UsbTransfer();
                g.rx.endpoint = 2;
                g.rx.callback = &echo;
                g.rx.page = page_alloc(64);
                usb_submit(g.host, g.rx);
            }
            else if (event == UsbEvent.setup)
            {
                assert(info.setup.request == 0x22);
                g.line_state = info.setup.value;
                usb_setup_reply(info.peer, null);
            }
        }

        UsbIdentity identity = UsbIdentity(device[], configs[], null);
        UsbPort dev;
        assert(usb_open(dev, loopback_device, UsbConfig(UsbMode.device), &on_event, null).succeeded);
        assert(usb_device_start(dev, &identity).succeeded);
        USBInterface host = Collection!USBInterface().create("acm-test-host", ObjectFlags.none, NamedArgument("port", "loop-host"));

        UsbPort host_port;
        host_port.port = loopback_host;
        void pump()
        {
            foreach (_; 0 .. 64)
            {
                usb_service(dev);
                usb_service(host_port);
                Collection!Stream().update_all();
                MonoTime when;
                if (usb_next_wakeup(host_port, when))
                    while (getTime() < when) {}
            }
        }
        pump();

        UsbAcmStream acm = Collection!UsbAcmStream().get("acm-test-host.acm0");
        assert(acm && acm.running && (acm.flags & ObjectFlags.dynamic));
        assert(acm._ep_rx == 0x81 && acm._ep_tx == 0x02 && acm._data == 1);
        assert(g.line_state == (UsbAcmStream.acm_dtr | UsbAcmStream.acm_rts));

        static struct Rx
        {
        nothrow @nogc:
            ubyte[512] bytes;
            size_t length;

            void recv(Stream, const(void)[] data, MonoTime)
            {
                bytes[length .. length + data.length] = cast(const(ubyte)[])data;
                length += data.length;
            }
        }
        Rx rx;
        acm.rx_handler(&rx.recv);

        assert(acm.send_bytes("hello"));
        pump();
        assert(rx.bytes[0 .. rx.length] == "hello" && acm.tx_bytes == 5 && acm.rx_bytes == 5);

        // more than the gadget's 64-byte transfers: it echoes in pieces, each ended by a zero-length packet
        ubyte[300] big;
        foreach (i, ref b; big)
            b = cast(ubyte)i;
        rx.length = 0;
        assert(acm.send_bytes(big[]));
        pump();
        assert(rx.bytes[0 .. rx.length] == big[]);

        // restarted, the stream gives back what it had armed and arms afresh
        acm.restart();
        pump();
        assert(acm.running && acm._rx_armed == UsbAcmStream.rx_depth);
        rx.length = 0;
        assert(acm.send_bytes("again"));
        pump();
        assert(rx.bytes[0 .. rx.length] == "again");

        // with no page to be had it neither listens nor sends, and takes both up again when one is freed
        rx.length = 0;
        assert(acm.send_bytes("wet"));
        acm._starved = true;
        pump();
        assert(rx.bytes[0 .. rx.length] == "wet" && acm._rx_armed == UsbAcmStream.rx_depth - 1);
        assert(acm.send_bytes("dry"));
        pump();
        assert(acm.running && acm.tx_queued() == 3);
        acm._starved = false;
        page_free(page_alloc(8));
        page_pool_wake();
        pump();
        assert(acm._rx_armed == UsbAcmStream.rx_depth && acm.tx_queued() == 0);
        assert(rx.bytes[0 .. rx.length] == "wetdry");

        // unplugged, the port destroys the stream it made
        usb_loopback_cable(false);
        pump();
        assert(Collection!UsbAcmStream().get("acm-test-host.acm0") is null);

        // one the user has already removed is left alone
        page_free(g.rx.page);
        usb_loopback_cable(true);
        pump();
        Collection!UsbAcmStream().get("acm-test-host.acm0").destroy();
        pump();
        usb_loopback_cable(false);
        pump();
        assert(host.peers.length == 0);

        usb_loopback_cable(true);
        usb_close(dev);
        foreach (ref t; g.tx)
            if (t.page)
                page_free(t.page);
        page_free(g.rx.page);
        host.destroy();
        Collection!BaseInterface().update_all();
    }
}
