/// Passing on every frame that the radio hears. These are members of driver.wifi_mac.port.WifiPort, which keeps the state.
module driver.wifi_mac.monitor;

mixin template MonitorPart()
{
nothrow @nogc:

    // Capture follows the channel of a running link, and steps aside while another link starts or moves.
    void step_monitor()
    {
        const ap = ap_up, joined = links[station_link] == Link.up;
        bool moving = station > Station.finding && station != Station.connected;
        foreach (i, ref a; aps[])
            moving |= a.wanted && (links[ap_link(i)] != Link.up || a.restart);
        const wanted = opened && !moving && (mode == WifiMode.monitor || (on_raw && mode != WifiMode.none));
        const ubyte number = ap ? ap_current : joined ? bss.channel : fixed_channel ? fixed_channel : index ? 36 : 1;
        const width = ap ? ap_width : joined ? station_width : WifiBandwidth.bw_20mhz;
        const ubyte centre = ap ? ap_centre : joined ? station_centre : number;
        final switch (links[monitor_link])
        {
        case Link.down:
            if (!wanted || links_moving || station == Station.finding || scan != Scan.none)
                return;
            if (!monitor_created)
                radio.create_link(monitor_link);
            monitor_created = true;
            monitor_channel = number;
            monitor_width = width;
            monitor_centre = centre;
            start_link(monitor_link, number, width, ap ? own.ht : joined && bss.ability.ht);
            return;
        case Link.up:
            if (!monitor_raised)
            {
                monitor_raised = true;
                channel = number;
                radio.raise_link(monitor_link, 0, macs[station_link]);
            }
            if (!wanted || monitor_channel != number || monitor_width != width || monitor_centre != centre)
            {
                monitor_raised = false;
                radio.lower_link(monitor_link);
                stop_link(monitor_link);
            }
            return;
        case Link.refused:
            links[monitor_link] = Link.down;
            if (!ap && !joined)
                fixed_channel = 0;
            return;
        case Link.starting:
        case Link.stopping:
            return;
        }
    }

    void take_raw(const(ubyte)[] frame)
    {
        if (on_raw && links[monitor_link] == Link.up)
            on_raw(Wifi(index), frame, monitor_rssi, channel);
    }
}
