module protocol.usb.iface;

version (usb):

import urt.array;
import urt.driver.usb;
import urt.log;
import urt.string;
import urt.time;

import manager;
import manager.base;
import manager.collection;

import router.iface;
import router.iface.packet;

nothrow @nogc:


static if (num_usb > 0):

final class USBInterface : BaseInterface
{
nothrow @nogc:
    // Ahead of Properties, which could not name these from inside a later static if.
    static if (usb_gadget_ports)
    {
        final ushort vendor_id() const pure
            => _vendor_id;
        final void vendor_id(ushort value)
        {
            _vendor_id = value;
            mark_set!(typeof(this), "vendor-id")();
            identity_changed();
        }

        final ushort product_id() const pure
            => _product_id;
        final void product_id(ushort value)
        {
            _product_id = value;
            mark_set!(typeof(this), "product-id")();
            identity_changed();
        }

        final const(char)[] manufacturer() const pure
            => _strings[0][];
        final void manufacturer(const(char)[] value)
        {
            _strings[0] = value.make_string();
            mark_set!(typeof(this), "manufacturer")();
            identity_changed();
        }

        final const(char)[] product() const pure
            => _strings[1][];
        final void product(const(char)[] value)
        {
            _strings[1] = value.make_string();
            mark_set!(typeof(this), "product")();
            identity_changed();
        }

        final const(char)[] serial() const pure
            => _strings[2][];
        final void serial(const(char)[] value)
        {
            _strings[2] = value.make_string();
            mark_set!(typeof(this), "serial")();
            identity_changed();
        }

        alias IdentityProperties = AliasSeq!(Prop!("vendor-id", vendor_id, "device"),
                                             Prop!("product-id", product_id, "device"),
                                             Prop!("manufacturer", manufacturer, "device"),
                                             Prop!("product", product, "device"),
                                             Prop!("serial", serial, "device"));
    }
    else
        alias IdentityProperties = AliasSeq!();
    alias Properties = AliasSeq!(Prop!("port", port),
                                 Prop!("mode", mode),
                                 Prop!("role", role),
                                 IdentityProperties);

    ~this() {}

    enum type_name = "usb";
    enum path = "/interface/usb";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!USBInterface, id, flags);
    }

    final const(char)[] port() const pure
        => _port[];
    final void port(const(char)[] value)
    {
        if (_port[] == value[])
            return;
        _port = value.make_string();
        mark_set!(typeof(this), "port")();
        restart();
    }

    final UsbMode mode() const pure
        => _mode;
    final void mode(UsbMode value)
    {
        if (_mode == value)
            return;
        _mode = value;
        mark_set!(typeof(this), "mode")();
        restart();
    }

    final UsbRole role() const
        => usb_role(_usb);

    static if (usb_host_ports)
    {
        // Host role: the peers attached now, each readable through urt.driver.usb until it detaches.
        final const(UsbPeer)[] peers() const pure
            => _peers[];
    }

    override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)* policy)
    {
        assert(false, "TODO: USB transfer packets");
    }

protected:

    override bool carrier() const
        => false;

    override bool validate() const
    {
        int index = usb_find_port(_port[]);
        if (index < 0)
            return false;
        UsbPortInfo info = usb_port_info(cast(ubyte)index);
        final switch (_mode)
        {
            case UsbMode.host:   return info.host;
            case UsbMode.device: return info.device;
            case UsbMode.otg:    return info.otg;
        }
    }

    override CompletionStatus startup()
    {
        ubyte index = cast(ubyte)usb_find_port(_port[]);
        UsbConfig cfg;
        cfg.mode = _mode;
        if (usb_open(_usb, index, cfg, &event_dispatch, cast(void*)this).failed)
        {
            log.error("port ", _port[], " failed to open");
            return CompletionStatus.error;
        }
        _active[index] = this;
        usb_set_ready_callback(&request_service);
        if (usb_role(_usb) == UsbRole.device && !start_device())
        {
            log.error("device identity rejected");
            return CompletionStatus.error;
        }
        request_service();
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_wakeup_armed)
        {
            g_app.cancel(&wakeup);
            _wakeup_armed = false;
        }
        if (_usb.is_open)
        {
            _active[_usb.port] = null;
            usb_close(_usb);
        }
        static if (usb_host_ports)
            _peers.clear();
        return CompletionStatus.complete;
    }

private:
    String _port;
    UsbPort _usb;
    UsbMode _mode;
    bool _wakeup_armed;

    __gshared USBInterface[num_usb] _active;
    package(protocol.usb) __gshared ubyte _service_doorbell;

    bool start_device()
    {
        static if (usb_gadget_ports)
            return start_gadget();
        else
            return false;
    }

    void on_event(UsbEvent event, ref const UsbEventInfo info)
    {
        static if (usb_host_ports && usb_gadget_ports)
        {
            if (event == UsbEvent.role_changed)
            {
                mark_set!(typeof(this), "role")();
                if (info.role == UsbRole.device && !start_device())
                    restart();
                return;
            }
        }
        static if (usb_host_ports)
            if (info.role == UsbRole.host)
                return on_host_event(event, info);
        static if (usb_gadget_ports)
            if (event == UsbEvent.setup)
                return on_setup(info);
        if (event == UsbEvent.configured || event == UsbEvent.disconnected)
            set_link(info.configuration != 0);
    }

    static if (usb_gadget_ports)
    {
        String[3] _strings;
        UsbIdentity _identity;
        const(char)[][3] _string_refs;
        ubyte[9] _config_descriptor;
        const(ubyte)[][1] _config_refs;
        ushort _vendor_id;
        ushort _product_id;
        ubyte[18] _device_descriptor;

        void identity_changed()
        {
            if (_usb.is_open && usb_role(_usb) == UsbRole.device)
                restart();
        }

        // A device with no functions yet: one configuration, no interfaces.
        bool start_gadget()
        {
            _device_descriptor = [ 18, UsbDescriptorType.device, 0x00, 0x02, 0, 0, 0, 64,
                                   cast(ubyte)_vendor_id, cast(ubyte)(_vendor_id >> 8), cast(ubyte)_product_id, cast(ubyte)(_product_id >> 8),
                                   0x00, 0x01, _strings[0].length ? 1 : 0, _strings[1].length ? 2 : 0, _strings[2].length ? 3 : 0, 1 ];
            _config_descriptor = [ 9, UsbDescriptorType.configuration, 9, 0, 0, 1, 0, 0x80, 50 ];
            _config_refs[0] = _config_descriptor[];
            foreach (i, ref s; _strings)
                _string_refs[i] = s[];
            _identity = UsbIdentity(_device_descriptor[], _config_refs[], _string_refs[]);
            return usb_device_start(_usb, &_identity).succeeded;
        }

        void on_setup(ref const UsbEventInfo info)
        {
            usb_setup_stall(info.peer);
        }
    }

    static if (usb_host_ports)
    {
        Array!UsbPeer _peers;

        void on_host_event(UsbEvent event, ref const UsbEventInfo info)
        {
            switch (event)
            {
                case UsbEvent.vbus_fault:
                    log.warning("VBUS overcurrent");
                    break;

                case UsbEvent.attached:
                    _peers ~= info.peer;
                    UsbDeviceDescriptor dd;
                    usb_parse_device_descriptor(usb_device_descriptor(info.peer), dd);
                    const(char)[] name = usb_peer_string(info.peer, UsbPeerString.product);
                    const(char)[] serial = usb_peer_string(info.peer, UsbPeerString.serial);
                    log.infof("attached {0,04x}:{1,04x} '{2}' serial '{3}'", dd.vendor_id, dd.product_id, name, serial);
                    set_link(true);
                    select_configuration(info.peer);
                    break;

                case UsbEvent.attach_failed:
                    log.warning("a device on the bus did not enumerate");
                    break;

                case UsbEvent.detached:
                    foreach (i, ref p; _peers[])
                    {
                        if (p.slot != info.peer.slot || p.generation != info.peer.generation)
                            continue;
                        _peers.remove(i);
                        break;
                    }
                    log.info("detached");
                    if (_peers.empty)
                        set_link(false);
                    break;

                default:
                    break;
            }
        }

        // TODO: configuration is the drivers' call once function drivers bind; until then take the first, as desktop hosts do.
        void select_configuration(UsbPeer peer)
        {
            const(ubyte)[] config = usb_config_descriptor(peer);
            if (config.length >= 9)
                usb_set_configuration(peer, config[5]);
        }
    }

    void service()
    {
        if (!_usb.is_open)
            return;
        if (usb_service(_usb))
            request_service();
        MonoTime when;
        if (!_wakeup_armed && usb_next_wakeup(_usb, when))
        {
            g_app.schedule(when, &wakeup);
            _wakeup_armed = true;
        }
    }

    void wakeup(MonoTime)
    {
        _wakeup_armed = false;
        service();
    }

    static void event_dispatch(void* context, UsbEvent event, ref const UsbEventInfo info)
    {
        (cast(USBInterface)context).on_event(event, info);
    }

    static void request_service()
    {
        ring_from_isr(_service_doorbell);
    }

    package(protocol.usb) static void service_ports(MonoTime)
    {
        foreach (iface; _active)
            if (iface !is null)
                iface.service();
    }
}
