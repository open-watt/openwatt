module driver.baremetal.wifi_scan;

version (wifi_scan):

import urt.mem;

import driver.wifi_mac;

import router.iface.wifi : ScanHandler;

nothrow @nogc:


// `read` returns how many results it wrote, so a full buffer may have left some out.
// If there is no memory for a larger one, `done` gets those that were read.
package void report_scan(alias read, alias allocate = (size_t count) => alloc_array!WifiScanResult(count))(scope ScanHandler done)
{
    WifiScanResult[] found;
    size_t n;
    while (n >= found.length)
    {
        auto larger = allocate(n ? n * 2 : 32);
        if (larger is null)
            break;
        free(found);
        found = larger;
        n = read(found);
    }
    done(found[0 .. n], found !is null);
    free(found);
}


static if (num_wifi > 0) {

static assert(wifi_supports_scan, "this radio driver cannot scan; add wifi_scan to PLATFORM_WITHOUT");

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


unittest
{
    static void check(size_t heard, size_t room, size_t expected, bool succeeds) nothrow @nogc
    {
        WifiScanResult[] allocate(size_t count)
            => count <= room ? alloc_array!WifiScanResult(count) : null;

        size_t read(WifiScanResult[] buf)
        {
            const n = heard < buf.length ? heard : buf.length;
            foreach (i, ref result; buf[0 .. n])
                result.rssi = cast(byte)(i % 100);
            return n;
        }

        uint calls;
        void done(scope const(WifiScanResult)[] results, bool ok)
        {
            ++calls;
            assert(ok == succeeds && results.length == expected);
            foreach (i, ref result; results)
                assert(result.rssi == i % 100);
        }
        report_scan!(read, allocate)(&done);
        assert(calls == 1);
    }

    check(0, 1000, 0, true);
    check(31, 1000, 31, true);
    check(33, 1000, 33, true);
    check(256, 1000, 256, true);
    check(300, 1000, 300, true);

    // A full buffer with no memory for a larger one may hold everything, or only the first results.
    check(32, 32, 32, true);
    check(256, 256, 256, true);
    check(300, 256, 256, true);

    check(5, 0, 0, false);
}
