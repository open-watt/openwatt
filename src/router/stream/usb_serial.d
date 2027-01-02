module router.stream.usb_serial;

version (serial):

version (ESP32_C3)
    version = USBSerialJTAG;
else version (ESP32_C5)
    version = USBSerialJTAG;
else version (ESP32_C6)
    version = USBSerialJTAG;
else version (ESP32_H2)
    version = USBSerialJTAG;
else version (ESP32_P4)
    version = USBSerialJTAG;
else version (ESP32_S3)
    version = USBSerialJTAG;
else version (ESP32_S31)
    version = USBSerialJTAG;
else version (ESP32_S2)
    version = USBCDC;

version (USBSerialJTAG)
    version = USBSerialAvailable;
else version (USBCDC)
    version = USBSerialAvailable;

version (USBSerialAvailable)
{
    import urt.meta;
    import urt.time;

    import manager;
    import manager.base;
    import manager.collection;
    import manager.plugin;

    import router.stream;

    // the drivers call this from their interrupt once received bytes are readable, and each numbers its read event 0
    alias SelectNotify = extern(C) void function(int event, int* task_woken) nothrow @nogc;
}

version (USBSerialJTAG)
{
    struct USBSerialJTAGConfig
    {
        uint tx_buffer_size;
        uint rx_buffer_size;
        int intr_priority;
    }

    extern(C) nothrow @nogc
    {
        int usb_serial_jtag_driver_install(USBSerialJTAGConfig* config);
        int usb_serial_jtag_driver_uninstall();
        bool usb_serial_jtag_is_driver_installed();
        bool usb_serial_jtag_is_connected();
        int usb_serial_jtag_read_bytes(void* buffer, uint length, uint ticks_to_wait);
        int usb_serial_jtag_write_bytes(const(void)* data, size_t length, uint ticks_to_wait);
        void usb_serial_jtag_set_select_notif_callback(SelectNotify callback);
    }
}
else version (USBCDC)
{
    extern(C) nothrow @nogc
    {
        int esp_usb_console_init();
        bool esp_usb_console_is_installed();
        ptrdiff_t esp_usb_console_read_buf(char* buffer, size_t length);
        ptrdiff_t esp_usb_console_write_buf(const(char)* data, size_t length);
        void cdcacm_set_select_notif_callback(SelectNotify callback);
    }
}

version (USBSerialAvailable):
nothrow @nogc:


class USBSerialStream : Stream
{
    alias Properties = AliasSeq!();
nothrow @nogc:

    ~this() {}

    enum type_name = "usb-serial";
    enum path = "/stream/usb-serial";
    enum singleton = true; // there is one port, and its driver has one receive hook

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!USBSerialStream, id, flags);
    }

    override ptrdiff_t transmit(const(void)[] data)
    {
        version (USBSerialJTAG)
        {
            // with no host reading, output goes nowhere rather than hold its pages until one returns
            if (!usb_serial_jtag_is_connected())
                return data.length;
            return usb_serial_jtag_write_bytes(data.ptr, data.length, 0);
        }
        else
            return esp_usb_console_write_buf(cast(const(char)*)data.ptr, data.length);
    }

    override CompletionStatus startup()
    {
        version (USBSerialJTAG)
        {
            if (!usb_serial_jtag_is_driver_installed())
            {
                USBSerialJTAGConfig config = { 1024, 1024 };
                if (usb_serial_jtag_driver_install(&config) != 0)
                    return CompletionStatus.error;
                _driver_owned = true;
            }
        }
        else
        {
            if (!esp_usb_console_is_installed() &&
                esp_usb_console_init() != 0)
                return CompletionStatus.error;
        }
        set_notify(&notified);
        ring(_doorbell);
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        set_notify(null);
        version (USBSerialJTAG)
        {
            if (_driver_owned)
            {
                usb_serial_jtag_driver_uninstall();
                _driver_owned = false;
            }
        }
        return CompletionStatus.complete;
    }

protected:
    // the driver holds what arrived before the handler did
    override void rx_handler_changed()
    {
        if (rx_handler)
            ring(_doorbell);
    }

private:
    version (USBSerialJTAG)
        bool _driver_owned;

    __gshared ubyte _doorbell;

    version (USBSerialJTAG)
        alias set_notify = usb_serial_jtag_set_select_notif_callback;
    else
        alias set_notify = cdcacm_set_select_notif_callback;

    extern(C) static void notified(int event, int* task_woken)
    {
        if (event == 0 && ring_from_isr(_doorbell))
            *task_woken = 1;
    }

    static void sweep(MonoTime when)
    {
        foreach (USBSerialStream stream; Collection!USBSerialStream().values)
        {
            if (!stream.is_remote)
                stream.receive(when);
        }
    }

    void receive(MonoTime when)
    {
        ubyte[256] buffer = void;
        while (running && rx_handler)
        {
            version (USBSerialJTAG)
                ptrdiff_t bytes = usb_serial_jtag_read_bytes(buffer.ptr, cast(uint)buffer.length, 0);
            else
                ptrdiff_t bytes = esp_usb_console_read_buf(cast(char*)buffer.ptr, buffer.length);
            if (bytes <= 0)
                return;
            incoming(buffer[0 .. bytes], when);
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
        USBSerialStream._doorbell = register_doorbell(&USBSerialStream.sweep, EventPriority.bulk);
    }
}
