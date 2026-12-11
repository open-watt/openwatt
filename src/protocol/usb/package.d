module protocol.usb;

version (usb):

import urt.driver.usb;
import urt.time : MonoTime;

import manager;
import manager.console.session : Session;
import manager.plugin;

public import protocol.usb.acm;
public import protocol.usb.iface;
public import protocol.usb.packet;

nothrow @nogc:


struct USBProtocolModule
{
    mixin DeclareStaticModule!"protocol.usb";
    static __gshared USBProtocolModule module_state;
nothrow @nogc:

    void init()
    {
        static if (num_usb > 0)
        {
            g_app.register_enum!UsbMode();
            g_app.register_enum!UsbRole();
            g_app.register_enum!UsbSpeed();
            g_app.console.register_collection!USBInterface();
            g_app.console.register_collection!UsbAcmStream();
            g_app.console.register_command!(cmd_peers, "peers")("/interface/usb", &this);
            USBInterface._service_doorbell = register_doorbell(&USBInterface.service_ports, EventPriority.bulk);
        }
    }

    static if (num_usb > 0)
    void cmd_peers(Session session, USBInterface iface)
    {
        foreach (peer; iface.peers)
        {
            UsbDeviceDescriptor dd;
            usb_parse_device_descriptor(usb_device_descriptor(peer), dd);
            const(ubyte)[] path = usb_peer_path(peer);
            UsbSpeed speed = usb_peer_speed(peer);
            const(char)[] manufacturer = usb_peer_string(peer, UsbPeerString.manufacturer);
            const(char)[] product = usb_peer_string(peer, UsbPeerString.product);
            const(char)[] serial = usb_peer_string(peer, UsbPeerString.serial);
            session.writef("{0}  {1,04x}:{2,04x}  class {3,02x}  {4}  '{5}' '{6}' serial '{7}'\n", path, dd.vendor_id, dd.product_id, dd.device_class, speed, manufacturer, product, serial);
        }
    }
}
