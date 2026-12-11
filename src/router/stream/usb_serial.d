module router.stream.usb_serial;

version (serial):

version (ESP32_S2):

import urt.meta;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.plugin;

import router.stream;

nothrow @nogc:


// The S2's ROM CDC console, which drives the OTG controller itself.
// TODO: an ACM function on the S2's OTG port, once the DWC2 backend lands, retires this
final class USBSerialStream : Stream
{
    alias Properties = AliasSeq!();
nothrow @nogc:

    ~this() {}

    enum type_name = "usb-serial";
    enum path = "/stream/usb-serial";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!USBSerialStream, id, flags);
    }

    override ptrdiff_t transmit(const(void)[] data)
        => esp_usb_console_write_buf(cast(const(char)*)data.ptr, data.length);

    override CompletionStatus startup()
    {
        if (!esp_usb_console_is_installed() && esp_usb_console_init() != 0)
            return CompletionStatus.error;
        return CompletionStatus.complete;
    }

protected:
    // the ROM console raises no receive event to this thread, so the RX side is polled
    override Duration rx_poll_interval() const
        => msecs(10);

    override void poll_rx(MonoTime now)
    {
        ubyte[256] buffer = void;
        for (;;)
        {
            ptrdiff_t bytes = esp_usb_console_read_buf(cast(char*)buffer.ptr, buffer.length);
            if (bytes <= 0)
                return;
            incoming(buffer[0 .. bytes], now);
        }
    }
}


struct USBSerialStreamModule
{
    mixin DeclareStaticModule!"stream.usb-serial";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_collection!USBSerialStream();
    }
}


private:

extern(C) nothrow @nogc
{
    int esp_usb_console_init();
    bool esp_usb_console_is_installed();
    ptrdiff_t esp_usb_console_read_buf(char* buffer, size_t length);
    ptrdiff_t esp_usb_console_write_buf(const(char)* data, size_t length);
}
