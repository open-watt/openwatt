module protocol.usb.packet;

version (usb):

import urt.driver.usb;
import urt.mem.pagepool;
import urt.time : getTime;
import urt.util : align_down, align_up;

import router.iface : MessageCallback;
import router.iface.packet;

nothrow @nogc:


struct UsbFrame
{
    enum Type = PacketType.usb;

    UsbSetup setup;
    UsbPeer peer;
    ubyte endpoint;
    UsbTransfer.Status status;
    bool zero_packet;
}

// What a packet carries below its payload while its transfer is in flight.
struct UsbInFlight
{
    UsbTransfer xfer;
    MessageCallback callback;
    int handle;
}

enum size_t usb_transfer_room = UsbInFlight.sizeof + UsbInFlight.alignof - 1;
static assert(usb_transfer_room <= packet_headroom);

// IN packets come from here: the payload starts and ends on the port's DMA boundary, so the cache maintenance around
// the controller's writes never touches the Packet or the transfer parked below the payload
Packet* alloc_usb_packet(ref const UsbPortInfo port, size_t bytes)
{
    size_t alignment = port.dma_alignment > size_t.sizeof ? port.dma_alignment : size_t.sizeof;
    Page* page = page_alloc(bytes.align_up(alignment), alignment, Packet.sizeof + packet_headroom);
    Packet* p = attach_packet(page);
    if (!p)
    {
        if (page)
            page_free(page);
        return null;
    }
    p.creation_time = getTime();
    p.truncate(bytes);
    p.reframe!UsbFrame();
    return p;
}

// The transfer lives in the packet's own headroom, below the payload; null if the packet lacks the room, which
// packet_mutable(packet, usb_transfer_room) gives it.
UsbInFlight* usb_park_transfer(Packet* packet, UsbTransfer.Callback callback)
{
    if (packet.headroom < usb_transfer_room)
        return null;
    ref const UsbFrame f = packet.hdr!UsbFrame();
    UsbInFlight* parked = cast(UsbInFlight*)(cast(size_t)packet.data.ptr - UsbInFlight.sizeof).align_down(UsbInFlight.alignof);
    *parked = UsbInFlight();
    parked.xfer.page = packet_lend_page(packet);
    parked.xfer.user_data = packet;
    parked.xfer.callback = callback;
    parked.xfer.setup = f.setup;
    parked.xfer.endpoint = f.endpoint;
    parked.xfer.zero_packet = f.zero_packet;
    return parked;
}

// From a parked transfer's callback: the packet it went out in, its bytes and status those the transfer came back with.
// The in-flight record stays readable until the packet's headroom is next written.
Packet* usb_unpark(ref UsbTransfer xfer)
{
    Packet* packet = cast(Packet*)xfer.user_data;
    packet_resync(packet);
    packet.hdr!UsbFrame.status = xfer.status;
    return packet;
}

UsbInFlight* usb_in_flight(ref UsbTransfer xfer)
    => cast(UsbInFlight*)&xfer;

bool is_in(ref const UsbFrame f) pure
    => ((f.endpoint ? f.endpoint : f.setup.request_type) & usb_dir_in) != 0;


unittest
{
    static if (is(typeof(loopback_host)))
    {
        import urt.time : MonoTime;

        enum ubyte vendor_read = 0x01, vendor_write = 0x02;
        static immutable ubyte[4] beef = [ 0xDE, 0xAD, 0xBE, 0xEF ];

        static void on_event(void* context, UsbEvent event, ref const UsbEventInfo info) nothrow @nogc
        {
            if (event == UsbEvent.attached)
                *cast(UsbPeer*)context = info.peer;
            if (event != UsbEvent.setup)
                return;
            if (info.setup.request == vendor_read)
            {
                Page* reply = page_alloc(beef.length);
                (cast(ubyte[])reply.data)[] = beef[];
                usb_setup_reply(info.peer, reply);
            }
            else
            {
                assert(info.setup.request == vendor_write && info.data.data == "hello");
                usb_setup_reply(info.peer, null);
            }
        }

        static immutable ubyte[18] device = [ 18, 1, 0x00, 0x02, 0, 0, 0, 64, 0x09, 0x12, 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 1 ];
        static immutable ubyte[9] config = [ 9, 2, 9, 0, 0, 1, 0, 0x80, 50 ];
        static immutable const(ubyte)[][1] configs = [ config[] ];
        UsbIdentity identity = UsbIdentity(device[], configs[], null);

        UsbPeer peer, gadget;
        UsbPort host, dev;
        assert(usb_open(host, loopback_host, UsbConfig(UsbMode.host), &on_event, &peer).succeeded);
        assert(usb_open(dev, loopback_device, UsbConfig(UsbMode.device), &on_event, &gadget).succeeded);
        assert(usb_device_start(dev, &identity).succeeded);

        void pump()
        {
            foreach (_; 0 .. 64)
            {
                usb_service(dev);
                usb_service(host);
                MonoTime when;
                if (usb_next_wakeup(host, when))
                    while (getTime() < when) {}
            }
        }
        pump();
        assert(peer.is_valid);

        __gshared Packet* done;
        static void on_done(ref UsbTransfer xfer) nothrow @nogc
        {
            done = usb_unpark(xfer);
        }

        UsbPortInfo port = usb_port_info(loopback_host);
        Packet* in_ = alloc_usb_packet(port, 64);
        in_.hdr!UsbFrame.setup = UsbSetup(usb_dir_in | UsbRequestType.vendor, vendor_read, 0, 0, 64);
        in_.hdr!UsbFrame.peer = peer;
        in_.vlan = 0x5ABC;
        const(void)* payload = in_.data.ptr;
        size_t headroom = in_.headroom;
        assert(headroom >= packet_headroom && cast(size_t)payload % port.dma_alignment == 0);
        UsbInFlight* parked = usb_park_transfer(in_, &on_done);
        assert(cast(void*)(parked + 1) <= payload && cast(void*)parked >= cast(void*)(in_ + 1));
        assert(usb_submit(peer, parked.xfer).succeeded);
        pump();
        assert(done is in_ && in_.type == PacketType.usb && in_.vlan == 0x5ABC);
        assert(in_.hdr!UsbFrame.status == UsbTransfer.Status.complete && in_.hdr!UsbFrame.peer == peer);
        assert(in_.data.ptr is payload && cast(const(ubyte)[])in_.data == beef[] && in_.headroom == headroom);
        assert(in_.alloc_prefix(packet_headroom) !is null);
        packet_free(in_);

        // a client's packet goes out in place: the frame is retyped and the transfer takes the room meant for headers
        Packet* out_ = alloc_packet!RawFrame("hello");
        payload = out_.data.ptr;
        ref UsbFrame f = out_.reframe!UsbFrame();
        f.setup = UsbSetup(UsbRequestType.vendor, vendor_write, 0, 0, 5);
        f.peer = peer;
        done = null;
        assert(usb_submit(peer, usb_park_transfer(out_, &on_done).xfer).succeeded);
        pump();
        assert(done is out_ && out_.data.ptr is payload && out_.data == "hello");
        assert(out_.hdr!UsbFrame.status == UsbTransfer.Status.complete);
        packet_free(out_);

        usb_close(dev);
        pump();
        usb_close(host);
    }
}
