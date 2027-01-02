module driver.baremetal.ble_hci;

version (ble):

// Built-in radios that speak HCI. The host is in protocol.ble.hci.

import urt.driver.ble_hci;
import urt.mem.temp;
import urt.time;

import manager;
import manager.collection;
import manager.console;
import manager.plugin;

import protocol.ble.hci;

nothrow @nogc:

static if (num_ble_hci > 0):


final class BuiltinHciBLEInterface : HciBLEInterface
{
    alias Properties = AliasSeq!(Prop!("port", port));
nothrow @nogc:

    ~this() {}

    enum type_name = "ble";
    enum path = "/interface/ble";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!BuiltinHciBLEInterface, id, flags);
    }

    // Properties...

    final ubyte port() const pure
        => _port;
    final void port(ubyte value)
    {
        if (_port == value)
            return;
        _port = value;
        mark_set!(typeof(this), "port")();
        restart();
    }

protected:

    override bool validate() const
        => _port < num_ble_hci;

    override bool hci_open()
    {
        _open_port = _port;
        return ble_hci_open(_open_port, &ready);
    }

    override bool hci_close()
        => ble_hci_close(_open_port);

    override HciState hci_state()
        => ble_hci_state(_open_port);

    override bool hci_send(const(ubyte)[] packet)
        => ble_hci_send(_open_port, packet);

    override bool hci_service(scope HciReceive receive)
        => ble_hci_service(_open_port, receive);

    override MonoTime hci_deadline()
        => ble_hci_deadline(_open_port);

    override HciScanTime hci_scan_time(bool links_open)
        => ble_hci_scan_time(_open_port, links_open);

    override uint hci_take_drops()
        => ble_hci_take_drops(_open_port);

private:

    ubyte _port;
    ubyte _open_port; // closing can outlast a change of port

    static void ready()
    {
        import protocol.ble : request_ble_service_from_ready;
        request_ble_service_from_ready();
    }
}


struct BuiltinHciBLEModule
{
    mixin DeclareStaticModule!"interface.ble.builtin";
nothrow @nogc:

    static void pre_init()
    {
        // builtin radios are fixed hardware; rediscovered each boot, not persisted
        foreach (ubyte i; 0 .. num_ble_hci)
        {
            auto iface = Collection!BuiltinHciBLEInterface().create(tconcat("ble", i + 1), ObjectFlags.dynamic);
            iface.port = i;
        }
    }

    static void init()
    {
        g_app.console.register_collection!BuiltinHciBLEInterface();
    }
}
