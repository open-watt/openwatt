module driver.linux.wifi_scan;

version (linux):
version (wifi_scan):

import urt.driver.wifi : WifiScanResult;
import urt.mem;
import urt.mem.temp;
import urt.meta.nullable : Nullable;
import urt.string;
import urt.time;

import manager;
import manager.collection;
import manager.console;
import manager.console.command : CommandCompletionState, CommandState;
import manager.console.live_view : LiveViewState;
import manager.console.table : Table;
import manager.plugin;

import router.iface.mac;

import driver.linux.wifi;

nothrow @nogc:


// Live view of nearby APs: re-scans on a timer and redraws a table each poll.
// Modelled on CollectionWatchState (the collection `print --watch` live view).
private final class WifiScanView : LiveViewState
{
nothrow @nogc:

    this(Session session, LinuxWifiRadio radio)
    {
        super(session, null);
        _radio = radio;
        radio.subscribe(&radio_state_changed);
        refresh();
    }

    ~this()
    {
        if (_radio)
            _radio.unsubscribe(&radio_state_changed);
    }

    override uint content_height()
        => cast(uint)_count;

    override uint header_rows()
        => 1;

    override CommandCompletionState update()
    {
        if (_radio && getSysTime() - _last_refresh >= 2.seconds)
            refresh();
        return super.update();
    }

    override void render_content(uint offset, uint count, uint width)
    {
        if (width != _prev_width)
        {
            _sticky_widths[] = 0;
            _prev_width = width;
        }

        Table table;
        table.add_column("BSSID");
        table.add_column("CH", Table.TextAlign.right);
        table.add_column("SIGNAL", Table.TextAlign.right);
        table.add_column("SSID");
        foreach (ref res; _results[0 .. _count])
        {
            table.add_row();
            table.cell(tconcat(MACAddress(res.bssid)));
            table.cell(tconcat(res.channel));
            table.cell(tconcat(res.rssi, " dBm"));
            table.untrusted_cell(res.ssid);
        }
        table.render_viewport(session, offset, count, _sticky_widths[]);
    }

    override const(char)[] status_text()
        => tconcat(_count, " APs | rescans every 2s");

private:
    ObjectRef!LinuxWifiRadio _radio;
    WifiScanResult[64] _results = void;
    size_t _count;
    SysTime _last_refresh;
    size_t[Table.max_cols] _sticky_widths;
    uint _prev_width;

    void radio_state_changed(ActiveObject radio, StateSignal signal)
    {
        if (signal != StateSignal.destroyed)
            return;
        radio.unsubscribe(&radio_state_changed);
        _radio = null;
        request_cancel();
    }

    void refresh()
    {
        _count = _radio.dump_scan_results(_results[]);
        _radio.trigger_scan();
        _last_refresh = getSysTime();
    }
}


struct LinuxScanModule
{
    mixin DeclareStaticModule!"interface.wifi.linux.scan";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_command!(scan_cmd, "scan")("/interface/wifi", null);
    }

    // /interface/wifi/scan [radio] -- live view of nearby APs; re-scans every
    // couple of seconds and redraws (q/Ctrl-C to quit). <radio> defaults to the
    // first wifi radio.
    static CommandState scan_cmd(Session session, Nullable!String radio)
    {
        LinuxWifiRadio r;
        foreach (rr; Collection!LinuxWifiRadio().values)
        {
            if (!radio) { r = rr; break; }
            if (rr.name == radio.value[]) { r = rr; break; }
        }
        if (!r)
        {
            session.write_line("no wifi radio found");
            return null;
        }
        return alloc!WifiScanView(session, r);
    }
}


unittest
{
    auto console = Console(null, StringLit!"scan-test");
    auto session = console.createSession!StringSession();
    scope(exit)
    {
        console.destroy_session(session);
        Collection!Session().update_all();
    }
    auto radio = Collection!LinuxWifiRadio().create("scan-test-radio", cast(ObjectFlags)(ObjectFlags.dynamic | ObjectFlags.disabled));
    auto view = alloc!WifiScanView(session, radio);
    radio.destroy();
    assert(view._radio is null);
    radio = Collection!LinuxWifiRadio().create("scan-test-radio", cast(ObjectFlags)(ObjectFlags.dynamic | ObjectFlags.disabled));
    assert(view._radio is null);
    assert(view.update() == CommandCompletionState.cancelled);
    free(view);
    radio.destroy();
}
