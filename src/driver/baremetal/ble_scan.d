module driver.baremetal.ble_scan;

version (ble_scan):
version (BK7231N):

import manager;
import manager.base;
import manager.collection;
import manager.console;
import manager.plugin;
import driver.baremetal.wifi : BuiltinWiFi;
import router.iface.mac : MACAddress;
import urt.string : toHexString;
import urt.time;

nothrow @nogc:

private extern(C) {
    void ow_ble_scan_start();
    alias HostOutput = extern(C) bool function(const(ubyte)*, uint) nothrow @nogc;
    void ow_ble_h4_set_output(HostOutput output);
    uint ow_ble_h4_feed(const(ubyte)* bytes, uint length);
    void rwip_schedule();
}

// Each HCI Command Complete unlocks the next command. Scan type 0 is passive.
// Use a 10 ms window per 50 ms interval to leave airtime for Wi-Fi.
private immutable ubyte[][] commands = [
    [1, 0x03, 0x0c, 0],                                // Reset
    [1, 0x01, 0x0c, 8, 0, 0, 0, 0, 0, 0, 0, 0x20],    // LE Meta Event
    [1, 0x01, 0x20, 8, 2, 0, 0, 0, 0, 0, 0, 0],       // LE Advertising Report
    [1, 0x0b, 0x20, 7, 0, 80, 0, 16, 0, 0, 0],        // LE Set Scan Parameters
    [1, 0x0c, 0x20, 2, 1, 0],                         // enable, report duplicates
];

struct BekenScanModule
{
    mixin DeclareStaticModule!"beken.ble_scan";
    static __gshared BekenScanModule module_state;
nothrow @nogc:

    ubyte doorbell;
    bool started, failed;
    size_t command, sent;
    ubyte[258] event;
    size_t used;
    uint reports;
    MACAddress address;
    byte rssi;
    ubyte[31] payload;
    ubyte payload_length;

    void init()
    {
        doorbell = register_doorbell(&service_radio, EventPriority.bulk);
        Collection!BuiltinWiFi().subscribe(&wifi_changed);
        g_app.console.register_command!(scan, "scan")("/interface/ble", &this);
    }

    void scan(Session session)
    {
        session.write_line("HCI commands completed ", command, "/", commands.length,
            ", failed ", failed, ", advertisements ", reports);
        if (reports)
            session.write_line(address, " RSSI ", rssi, " data ", toHexString(payload[0 .. payload_length]));
    }

    void wifi_changed(BaseObject obj, CollectionEvent event)
    {
        auto radio = dyn_cast!BuiltinWiFi(obj);
        if (event == CollectionEvent.added)
            radio.subscribe(&wifi_state);
        else
            radio.unsubscribe(&wifi_state);
    }

    void wifi_state(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.online && !started)
            ring(doorbell);
    }

    void service()
    {
        if (!started)
        {
            started = true;
            log.info("Starting passive BLE scan");
            ow_ble_h4_set_output(&receive);
            ow_ble_scan_start();
        }
        rwip_schedule();
        if (failed || command == commands.length || sent == commands[command].length)
            return;
        auto remaining = commands[command][sent .. $];
        sent += ow_ble_h4_feed(remaining.ptr, cast(uint)remaining.length);
        rwip_schedule();
    }

    void on_event(const(ubyte)[] frame)
    {
        if (frame[1] == 0x0e && frame.length >= 7 && command < commands.length)
        {
            auto cmd = commands[command];
            if (frame[4 .. 6] != cmd[1 .. 3])
                return;
            if (frame[6])
            {
                failed = true;
                log.error("HCI command ", command, " status ", frame[6]);
                return;
            }
            ++command;
            sent = 0;
            if (command == commands.length)
                log.info("Passive BLE scan enabled");
            else
                ring(doorbell);
        }
        if (frame.length < 5 || frame[1] != 0x3e || frame[3] != 2)
            return;
        auto data = frame[5 .. $];
        foreach (i; 0 .. frame[4])
        {
            if (data.length < 10 || data[8] > payload.length || data.length < 10 + data[8])
                return;
            foreach (j; 0 .. 6)
                address.b[j] = data[7-j];
            payload_length = data[8];
            payload[0 .. payload_length] = data[9 .. 9 + payload_length];
            rssi = cast(byte)data[9 + payload_length];
            if (++reports == 1)
                log.info("First BLE advertisement ", address, " RSSI ", rssi, " data ", toHexString(payload[0 .. payload_length]));
            data = data[10 + payload_length .. $];
        }
    }

    static extern(C) bool receive(const(ubyte)* bytes, uint length)
    {
        auto s = &module_state;
        foreach (b; bytes[0 .. length])
        {
            if (!s.used && b != 4)
                return false;
            s.event[s.used++] = b;
            if (s.used >= 3 && s.used == 3 + s.event[2])
            {
                s.on_event(s.event[0 .. s.used]);
                s.used = 0;
            }
        }
        return true;
    }

    static void service_radio(MonoTime)
    {
        module_state.service();
    }
}

extern(C) void ow_ble_ready()
{
    ring_from_isr(BekenScanModule.module_state.doorbell);
}
