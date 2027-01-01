module driver.baremetal.wifi_scan;

version (wifi_scan):

import driver.wifi_mac;

static if (num_wifi > 0) {

static assert(wifi_supports_scan, "this radio driver cannot scan; add wifi_scan to PLATFORM_WITHOUT");

import urt.mem;
import urt.mem.temp;
import urt.meta.enuminfo : enum_key_from_value;

import manager;
import manager.collection;
import manager.console;
import manager.console.command : CommandCompletionState, CommandState;
import manager.console.table : Table;
import manager.plugin;

import router.iface.mac;

import driver.baremetal.wifi;

nothrow @nogc:


private final class ScanState : CommandState
{
nothrow @nogc:

    ~this() {}

    this(Session session, BuiltinWiFi radio)
    {
        super(session);
        _radio = radio;
    }

    bool start()
    {
        WifiScanConfig cfg;
        return _radio.start_scan(cfg, &show);
    }

    override CommandCompletionState update()
    {
        if (!_done && !_radio)
            _done = true;
        return _done ? CommandCompletionState.finished : CommandCompletionState.in_progress;
    }

    override void request_cancel()
    {
        if (_done)
            return;
        _done = true;
        if (_radio)
            _radio.cancel_scan();
    }

private:
    ObjectRef!BuiltinWiFi _radio;
    bool _done;

    void show(scope const(WifiScanResult)[] results, bool ok)
    {
        if (_done)
            return;
        _done = true;
        if (!ok)
            return session.write_line("scan failed");
        Table table;
        table.add_column("BSSID");
        table.add_column("CH", Table.TextAlign.right);
        table.add_column("SIGNAL", Table.TextAlign.right);
        table.add_column("AUTH");
        table.add_column("SSID");
        foreach (ref result; results)
        {
            table.add_row();
            table.cell(tconcat(MACAddress(result.bssid)));
            table.cell(tconcat(result.channel));
            table.cell(tconcat(result.rssi, " dBm"));
            table.cell(enum_key_from_value!WifiAuth(result.auth));
            table.untrusted_cell(result.ssid);
        }
        table.render_viewport(session, 0, cast(uint)results.length);
    }
}


struct BuiltinScanModule
{
    mixin DeclareStaticModule!"interface.wifi.builtin.scan";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_command!(scan, "scan")("/interface/wifi", null);
    }

    static CommandState scan(Session session, BuiltinWiFi radio)
    {
        auto state = alloc!ScanState(session, radio);
        if (state.start())
            return state;
        session.write_line("radio is not ready to scan");
        free(state);
        return null;
    }
}

}
