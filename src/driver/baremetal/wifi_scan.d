module driver.baremetal.wifi_scan;

version (wifi_scan):

import driver.wifi_mac;

static if (num_wifi > 0) {

static assert(wifi_supports_scan, "this radio driver cannot scan; add wifi_scan to PLATFORM_WITHOUT");

import urt.mem;
import urt.mem.temp;
import urt.meta.enuminfo : enum_key_from_value;
import urt.time;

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
        g_app.console.register_command!(probe, "probe")("/interface/wifi", null);
    }

    static void probe(Session session, BuiltinWiFi radio)
    {
        run_probe(session, radio.wifi);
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


private:

// Test image only: drives the uRT driver directly and never returns the radio to OpenWatt.
import driver.watchdog : watchdog_feed;
extern(C) int esp_get_free_heap_size() nothrow @nogc;
extern(C) void vTaskDelay(uint) nothrow @nogc;
extern(C) extern __gshared int probe_fail_read, probe_refuse_stop, probe_reads, probe_clears;

enum Read : ubyte { all, none, sizes }
__gshared Read p_read;
__gshared uint p_event, p_events;
__gshared size_t p_null, p_short, p_all, p_good;
__gshared bool p_untouched, p_restart, p_reopen;
__gshared Wifi* p_wifi;
__gshared WifiScanResult[64] p_rows;

void probe_event(Wifi wifi, WifiEvent event, const(void)*)
{
    if (event != WifiEvent.scan_done && event != WifiEvent.scan_failed)
        return;
    p_event = event == WifiEvent.scan_done ? 1 : 2;
    ++p_events;
    if (p_reopen)
    {
        p_reopen = false;
        wifi_close(*p_wifi);
        WifiConfig open;
        WifiScanConfig any;
        p_restart = cast(bool)wifi_open(*p_wifi, 0, open);
        wifi_set_event_callback(*p_wifi, &probe_event);
        p_restart &= cast(bool)wifi_set_mode(*p_wifi, WifiMode.sta) && wifi_scan_start(*p_wifi, any);
        return;
    }
    if (event != WifiEvent.scan_done || p_read == Read.none)
        return;
    if (p_read == Read.sizes)
    {
        p_null = wifi_scan_get_results(wifi, null);
        WifiScanResult[2] two;
        two[0].channel = two[1].channel = 99;
        p_short = wifi_scan_get_results(wifi, two[]);
        p_untouched = two[0].channel == 99 && two[1].channel == 99;
    }
    p_all = wifi_scan_get_results(wifi, p_rows[]);
    p_good = 0;
    foreach (i, ref r; p_rows[0 .. p_all])
    {
        bool good = r.channel >= 1 && r.channel <= 13 && r.rssi < 0;
        foreach (ref q; p_rows[0 .. i])
            good &= q.bssid != r.bssid;
        p_good += good;
    }
    WifiScanConfig any;
    p_restart = cast(bool)wifi_scan_start(wifi, any);
}

uint probe_wait(ref Wifi wifi, uint limit)
{
    MonoTime start = getTime();
    uint ms;
    do
    {
        wifi_service(wifi);
        watchdog_feed();
        vTaskDelay(10);
        ms = cast(uint)(getTime() - start).as!"msecs";
    }
    while (!p_event && ms < limit);
    return ms;
}

bool probe_start(ref Wifi wifi, ubyte channel = 0)
{
    WifiScanConfig cfg;
    cfg.channel = channel;
    p_event = 0;
    p_all = p_good = 0;
    probe_reads = probe_clears = 0;
    return cast(bool)wifi_scan_start(wifi, cfg);
}

// How long until another scan is accepted, and how that one ends.
void probe_next(Session session, ref Wifi wifi, const(char)[] what)
{
    uint waited;
    while (!probe_start(wifi) && waited < 6_000)
    {
        p_event = 0;
        waited += probe_wait(wifi, 20);
    }
    uint ms = probe_wait(wifi, 8_000);
    session.write_line(tconcat("probe ", what, ": next accepted after ", waited, " ms, event ", p_event, " in ", ms, " ms, networks ", p_all));
}

void run_probe(Session session, ref Wifi radio)
{
    Wifi wifi = radio;
    wifi_set_event_callback(wifi, &probe_event);
    wifi_set_mode(wifi, WifiMode.sta);
    uint ms;

    p_read = Read.sizes;
    bool ok = probe_start(wifi);
    ms = probe_wait(wifi, 8_000);
    session.write_line(tconcat("probe sizes: start ", ok, " event ", p_event, " ", ms, " ms, empty ", p_null, " short ", p_short, " untouched ", p_untouched, " all ", p_all, " good ", p_good, " restart-in-callback ", p_restart));
    p_read = Read.all;
    probe_next(session, wifi, "sizes");

    probe_fail_read = 1;
    probe_start(wifi);
    probe_wait(wifi, 8_000);
    session.write_line(tconcat("probe failed-read: event ", p_event, " returned ", p_all, " reads ", probe_reads, " clears ", probe_clears));
    probe_fail_read = -1;
    probe_next(session, wifi, "failed-read");

    p_read = Read.none;
    uint done;
    probe_start(wifi, 6);
    probe_wait(wifi, 5_000);
    int before = esp_get_free_heap_size();
    foreach (i; 0 .. 20)
    {
        if (probe_start(wifi, 6))
        {
            probe_wait(wifi, 5_000);
            done += p_event == 1 && probe_clears == 1;
        }
    }
    session.write_line(tconcat("probe abandoned: ", done, " of 20, free heap before ", before, " after ", esp_get_free_heap_size()));
    p_read = Read.all;

    static immutable WifiMode[2] modes = [WifiMode.ap, WifiMode.none];
    static immutable string[2] names = ["cut-by-ap", "cut-by-none"];
    foreach (i; 0 .. 2)
    {
        ok = probe_start(wifi);
        probe_wait(wifi, 300);
        bool early = p_event != 0;
        bool mode = cast(bool)wifi_set_mode(wifi, modes[i]);
        ms = probe_wait(wifi, 6_000);
        session.write_line(tconcat("probe ", names[i], ": start ", ok, " early ", early, " mode ", mode, " event ", p_event, " after ", ms, " ms, networks ", p_all));
        probe_next(session, wifi, names[i]);
        wifi_set_mode(wifi, WifiMode.sta);
        probe_next(session, wifi, "back-to-sta");
    }

    foreach (i; 0 .. 2)
    {
        probe_start(wifi);
        probe_wait(wifi, 300);
        probe_refuse_stop = i;
        uint events = p_events;
        wifi_scan_stop(wifi);
        WifiScanConfig any;
        bool again = cast(bool)wifi_scan_start(wifi, any);
        probe_refuse_stop = 0;
        session.write_line(tconcat("probe stop-refused ", i, ": start at once ", again));
        probe_next(session, wifi, "stop");
        session.write_line(tconcat("probe stop: events delivered ", p_events - events, " (1 expected)"));
    }

    probe_start(wifi);
    probe_wait(wifi, 300);
    wifi_set_mode(wifi, WifiMode.none);
    wifi_scan_stop(wifi);
    wifi_set_mode(wifi, WifiMode.sta);
    probe_next(session, wifi, "stop-after-mode");

    probe_start(wifi);
    probe_wait(wifi, 300);
    wifi_close(wifi);
    WifiConfig cfg;
    ok = cast(bool)wifi_open(wifi, 0, cfg);
    wifi_set_event_callback(wifi, &probe_event);
    wifi_set_mode(wifi, WifiMode.sta);
    session.write_line(tconcat("probe reopen: ", ok));
    probe_next(session, wifi, "reopen");

    p_wifi = &wifi;
    p_reopen = true;
    probe_start(wifi);
    probe_wait(wifi, 8_000);
    uint first = p_event;
    p_event = 0;
    probe_clears = 0;
    ms = probe_wait(wifi, 8_000);
    session.write_line(tconcat("probe reopen-in-callback: first event ", first, " reopened and started ", p_restart, ", then event ", p_event, " in ", ms, " ms, networks ", p_all, " clears ", probe_clears));
    probe_next(session, wifi, "reopen-in-callback");
    session.write_line("probe end");
}

}
