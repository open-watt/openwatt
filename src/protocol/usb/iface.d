module protocol.usb.iface;

version (usb):

import urt.array;
import urt.crc;
import urt.driver.gpio : gpio_count;
import urt.driver.usb;
import urt.lifetime : move;
import urt.log;
import urt.string;
import urt.time;

import manager;
import manager.base;
import manager.collection;

import router.iface;
import router.iface.packet;

import protocol.usb.acm;
import protocol.usb.packet;

nothrow @nogc:


static if (num_usb > 0):

static if (usb_gadget_ports)
{
    // A device port's configuration, which its exported functions describe themselves into.
    struct UsbConfigBuilder
    {
    nothrow @nogc:
        Array!ubyte bytes;
        ushort bulk_max_packet;
        ubyte interfaces;
        ubyte next_in = 1;
        ubyte next_out = 1;

        ubyte add_interface()
            => interfaces++;
        ubyte endpoint_in()
            => cast(ubyte)(usb_dir_in | next_in++);
        ubyte endpoint_out()
            => next_out++;
    }

    // A function a device port exports: it describes itself into the port's configuration and answers the class
    // requests to its interfaces.
    extern (C++) interface UsbFunction
    {
    nothrow @nogc:
        void describe(ref UsbConfigBuilder b);
        bool owns_interface(ubyte interface_) const pure;
        bool on_setup(ref const UsbEventInfo info);
    }
}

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

    static if (usb_host_ports)
    {
        final byte vbus_gpio() const pure
            => _vbus_gpio;
        final void vbus_gpio(byte value)
        {
            if (_vbus_gpio == value)
                return;
            _vbus_gpio = value;
            mark_set!(typeof(this), "vbus-gpio")();
            restart();
        }

        alias HostProperties = Prop!("vbus-gpio", vbus_gpio, "host");
    }
    else
        alias HostProperties = AliasSeq!();
    alias Properties = AliasSeq!(Prop!("port", port),
                                 Prop!("mode", mode),
                                 Prop!("role", role),
                                 HostProperties,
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

    static if (usb_gadget_ports)
    {
        // Device role: a function joins the port's configuration, and the host sees the port reconnect.
        final void export_function(UsbFunction function_)
        {
            _exports ~= function_;
            reconnect();
        }

        final void withdraw_function(UsbFunction function_)
        {
            _exports.remove_first(function_);
            reconnect();
        }
    }

    static if (usb_host_ports)
    {
        // Host role: the peers attached now, each readable through urt.driver.usb until it detaches.
        final const(UsbPeer)[] peers() const pure
            => _peers[];
    }

    // Device role: the host's handle while it is connected.
    final UsbPeer host_peer() const pure
        => _host;

    // The function a fixed-function port has in silicon, which a stream takes rather than exporting its own.
    final const(UsbAcmFunction)* fixed_function() const
        => _usb.is_open ? usb_port_info(_usb.port).fixed : null;

    // A PacketType.usb packet is one transfer to its frame's peer. An IN comes back to subscribers as the same packet,
    // its frame holding the status; the callback reports either direction.
    override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)* policy)
    {
        if (packet.type != PacketType.usb || packet.hdr!UsbFrame.peer.port != _usb.port)
            return drop_tx(packet);
        packet = packet_mutable(packet, usb_transfer_room);
        if (!packet)
        {
            add_tx_drop();
            return -1;
        }
        UsbInFlight* parked = usb_park_transfer(packet, &transfer_done);
        parked.callback = callback;
        parked.handle = _next_handle = _next_handle == int.max ? 1 : _next_handle + 1;
        if (usb_submit(packet.hdr!UsbFrame.peer, parked.xfer).failed)
            return drop_tx(packet);
        return parked.handle;
    }

protected:

    override bool carrier() const
        => false;

    override bool validate() const
    {
        int index = usb_find_port(_port[]);
        if (index < 0)
            return false;
        static if (usb_host_ports)
            if (_vbus_gpio >= cast(int)gpio_count())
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
        static if (usb_host_ports)
            cfg.vbus_enable_gpio = _vbus_gpio;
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
        static if (usb_host_ports)
            while (!_functions.empty)
                unbind(0);
        if (_usb.is_open)
        {
            ubyte index = _usb.port;
            usb_close(_usb);
            _active[index] = null;
        }
        static if (usb_host_ports)
            _peers.clear();
        return CompletionStatus.complete;
    }

private:
    String _port;
    UsbPort _usb;
    UsbPeer _host;
    int _next_handle;
    UsbMode _mode;
    bool _wakeup_armed;

    __gshared USBInterface[num_usb] _active;
    package(protocol.usb) __gshared ubyte _service_doorbell;

    bool start_device()
    {
        static if (usb_gadget_ports)
            if (!fixed_function)
                return start_gadget();
        return usb_device_start(_usb, null).succeeded;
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
        if (event == UsbEvent.connected)
            _host = info.peer;
        else if (event == UsbEvent.configured || event == UsbEvent.disconnected)
            set_link(info.configuration != 0);
    }

    static if (usb_gadget_ports)
    {
        String[3] _strings;
        Array!UsbFunction _exports;
        Array!ubyte _config;
        UsbIdentity _identity;
        const(char)[][3] _string_refs;
        const(ubyte)[][1] _config_refs;
        ushort _vendor_id;
        ushort _product_id;
        ubyte[18] _device_descriptor;

        void identity_changed()
        {
            if (_usb.is_open && usb_role(_usb) == UsbRole.device)
                restart();
        }

        void reconnect()
        {
            if (!_usb.is_open || usb_role(_usb) != UsbRole.device)
                return;
            usb_device_stop(_usb);
            if (!start_device())
                restart();
        }

        // One configuration of the exported functions. bcdDevice follows the configuration, so a host never applies a
        // driver binding it cached for another function set under the same VID:PID.
        bool start_gadget()
        {
            UsbConfigBuilder b;
            b.bulk_max_packet = usb_bulk_max_packet(usb_port_info(_usb.port));
            static immutable ubyte[9] head = [ 9, UsbDescriptorType.configuration, 0, 0, 0, 1, 0, 0x80, 50 ];
            b.bytes ~= head[];
            foreach (f; _exports[])
                f.describe(b);
            ubyte[] config = b.bytes[];
            config[2] = cast(ubyte)config.length;
            config[3] = cast(ubyte)(config.length >> 8);
            config[4] = b.interfaces;
            _config = b.bytes.move;
            ushort version_ = calculate_crc!(Algorithm.crc16_usb)(_config[]);
            bool composite = !_exports.empty;
            _device_descriptor = [ 18, UsbDescriptorType.device, 0x00, 0x02,
                                   composite ? UsbClass.misc : 0, composite ? 2 : 0, composite ? 1 : 0, 64,
                                   cast(ubyte)_vendor_id, cast(ubyte)(_vendor_id >> 8), cast(ubyte)_product_id, cast(ubyte)(_product_id >> 8),
                                   cast(ubyte)version_, cast(ubyte)(version_ >> 8),
                                   _strings[0].length ? 1 : 0, _strings[1].length ? 2 : 0, _strings[2].length ? 3 : 0, 1 ];
            _config_refs[0] = _config[];
            foreach (i, ref s; _strings)
                _string_refs[i] = s[];
            _identity = UsbIdentity(_device_descriptor[], _config_refs[], _string_refs[]);
            return usb_device_start(_usb, &_identity).succeeded;
        }

        void on_setup(ref const UsbEventInfo info)
        {
            if ((info.setup.request_type & UsbRequestType.recipient_mask) == UsbRequestType.interface_)
            {
                foreach (f; _exports[])
                    if (f.owns_interface(cast(ubyte)info.setup.index) && f.on_setup(info))
                        return;
            }
            usb_setup_stall(info.peer);
        }
    }

    static if (usb_host_ports)
    {
        struct Function
        {
            UsbPeer peer;
            ObjectRef!BaseObject object;
        }

        Array!UsbPeer _peers;
        Array!Function _functions;
        byte _vbus_gpio = -1;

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
                    for (size_t i = _functions.length; i-- > 0; )
                        if (_functions[i].peer == info.peer)
                            unbind(i);
                    log.info("detached");
                    if (_peers.empty)
                        set_link(false);
                    break;

                case UsbEvent.configured:
                    if (info.configuration != 0)
                        bind_functions(info.peer);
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

        // TODO: a registry of function drivers, matched by class or VID:PID, once there is more than one
        void bind_functions(UsbPeer peer)
        {
            Array!ActiveObject found;
            UsbAcmStream.bind(this, peer, found);
            foreach (object; found[])
                _functions ~= Function(peer, ObjectRef!BaseObject(object));
        }

        void unbind(size_t i)
        {
            BaseObject object = _functions[i].object;
            _functions.remove(i);
            if (object)
                object.destroy();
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

    void transfer_complete(Packet* packet, MessageCallback callback, int handle)
    {
        ref const UsbFrame f = packet.hdr!UsbFrame();
        if (callback)
            callback(handle, message_state(f.status));
        if (receives(f) && running)
            return dispatch(packet);
        if (f.status == UsbTransfer.Status.complete)
            add_tx_frame(packet.length);
        else
            add_tx_drop();
        packet_free(packet);
    }

    bool receives(ref const UsbFrame f)
        => f.endpoint ? ((f.endpoint & usb_dir_in) != 0) == (usb_role(_usb) == UsbRole.host) : f.setup.is_in;

    static MessageState message_state(UsbTransfer.Status status) pure
    {
        switch (status)
        {
            case UsbTransfer.Status.complete:   return MessageState.complete;
            case UsbTransfer.Status.timeout:    return MessageState.timeout;
            case UsbTransfer.Status.cancelled:  return MessageState.aborted;
            case UsbTransfer.Status.gone:       return MessageState.delivery_failed;
            default:                            return MessageState.failed;
        }
    }

    static void transfer_done(ref UsbTransfer xfer)
    {
        UsbInFlight* parked = usb_in_flight(xfer);
        MessageCallback callback = parked.callback;
        int handle = parked.handle;
        Packet* packet = usb_unpark(xfer);
        _active[packet.hdr!UsbFrame.peer.port].transfer_complete(packet, callback, handle);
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


unittest
{
    static if (is(typeof(loopback_host)))
    {
        import urt.mem.pagepool : page_alloc;

        import manager.expression : NamedArgument;

        USBInterface host = Collection!USBInterface().create("usb-test-host", ObjectFlags.none, NamedArgument("port", "loop-host"));
        USBInterface gadget = Collection!USBInterface().create("usb-test-gadget", ObjectFlags.disabled, NamedArgument("port", "loop-device"));
        gadget.mode = UsbMode.device;
        gadget.vendor_id = 0x1209;
        gadget.disabled = false;
        Collection!BaseInterface().update_all();
        Collection!BaseInterface().update_all();
        assert(host.running && gadget.running && !host.link_up && !gadget.link_up);

        void pump()
        {
            foreach (_; 0 .. 64)
            {
                usb_service(gadget._usb);
                usb_service(host._usb);
                MonoTime when;
                if (usb_next_wakeup(host._usb, when))
                    while (getTime() < when) {}
            }
        }
        pump();
        assert(host.peers.length == 1 && host.link_up && gadget.link_up);

        static struct Seen
        {
        nothrow @nogc:
            const(Packet)* packet;
            ubyte[18] bytes;
            int handle;
            MessageState state;

            void incoming(const(Packet)* p, BaseInterface, PacketDirection, void*)
            {
                packet = p;
                bytes[0 .. p.length] = cast(const(ubyte)[])p.data;
            }

            void done(int h, MessageState s)
            {
                handle = h;
                state = s;
            }
        }
        Seen seen;
        host.subscribe(&seen.incoming, PacketFilter(type: PacketType.usb, direction: PacketDirection.incoming));

        // a control IN goes out and comes back to the subscribers as the same packet, filled
        Packet* p = alloc_usb_packet(usb_port_info(loopback_host), 18);
        ref UsbFrame f = p.hdr!UsbFrame();
        f.setup = UsbSetup(usb_dir_in, UsbRequest.get_descriptor, UsbDescriptorType.device << 8, 0, 18);
        f.peer = host.peers[0];
        int handle = host.forward(p, &seen.done);
        assert(handle > 0);
        pump();
        assert(seen.handle == handle && seen.state == MessageState.complete && seen.packet is p);
        assert(seen.bytes[0] == 18 && seen.bytes[8] == 0x09 && seen.bytes[9] == 0x12 && host.rx_packets == 1);

        // a request the gadget does not answer stalls, and the callback says so
        Packet* q = alloc_packet!RawFrame("hi");
        ref UsbFrame g = q.reframe!UsbFrame();
        g.setup = UsbSetup(UsbRequestType.vendor, 0x42, 0, 0, 2);
        g.peer = host.peers[0];
        handle = host.forward(q, &seen.done);
        pump();
        assert(seen.handle == handle && seen.state == MessageState.failed && host.tx_dropped == 1);

        host.unsubscribe(&seen.incoming);
        gadget.destroy();
        pump();
        assert(host.peers.length == 0 && !host.link_up);
        host.destroy();
        Collection!BaseInterface().update_all();
    }
}
