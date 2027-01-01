/// What a region allows on each channel.
module driver.wifi_mac.channel;

import driver.wifi_mac.ht : fit_width;
import urt.driver.wifi : WifiBandwidth;
import urt.driver.wifi_radio : Ability, centre_channel, frequency, needs_radar_check, WifiRegion;

nothrow @nogc:

// Return the lowest EIRP on any occupied channel, or zero for a prohibited link.
ubyte link_limit(ref const WifiRegion region, uint port, ubyte channel, WifiBandwidth width, bool initiating, ubyte advertised = 0) pure
{
    if (!frequency(port, channel) || fit_width(channel, width) != width)
        return 0;
    const span = 2 * ((1u << width) - 1);
    const standard = centre_channel(channel, width);
    const centre = advertised ? advertised : standard;
    if (centre != standard && (port || width != WifiBandwidth.bw_40mhz || (centre + 2 != channel && channel + 2 != centre)))
        return 0;
    ubyte least = ubyte.max;
    for (uint n = centre - span; n <= centre + span; n += 4)
    {
        const limit = region.limit(n);
        if (!frequency(port, n) || (initiating && (limit.quiet || needs_radar_check(n))))
            return 0;
        if (limit.dbm < least)
            least = limit.dbm;
    }
    return least;
}

WifiBandwidth station_bandwidth(ref const WifiRegion region, uint port, ubyte channel, ref const Ability peer, WifiBandwidth limit) pure
{
    alias W = WifiBandwidth;
    if (peer.primary != channel || !peer.centre40 || limit < W.bw_40mhz || peer.width < W.bw_40mhz)
        return W.bw_20mhz;
    if (!link_limit(region, port, channel, W.bw_40mhz, false, peer.centre40))
        return W.bw_20mhz;
    if (peer.centre80 && limit >= W.bw_80mhz && peer.width >= W.bw_80mhz &&
        link_limit(region, port, channel, W.bw_80mhz, false, peer.centre80))
        return W.bw_80mhz;
    return W.bw_40mhz;
}

unittest
{
    import driver.wifi_mac.region : unknown_region;
    alias W = WifiBandwidth;
    WifiRegion region = unknown_region;
    assert(link_limit(region, 1, 36, W.bw_80mhz, true) == 13);
    assert(!link_limit(region, 1, 52, W.bw_20mhz, true));
    assert(link_limit(region, 1, 52, W.bw_20mhz, false));
    assert(!link_limit(region, 1, 149, W.bw_20mhz, true));
    assert(!link_limit(region, 1, 132, W.bw_80mhz, false));
    region.limits[2] = 0;
    assert(!link_limit(region, 1, 36, W.bw_20mhz, false));
    region.limits[5] = 8;
    assert(link_limit(region, 1, 116, W.bw_80mhz, false) == 8);
    region.limits[5] = 0;
    assert(!link_limit(region, 1, 116, W.bw_80mhz, false));
}

unittest
{
    import driver.wifi_mac.ht : parse_ability, put_ht_capability, put_ht_operation;
    import driver.wifi_mac.region : unknown_region;
    import urt.driver.wifi_radio : ht_wide;
    alias W = WifiBandwidth;
    Ability local;
    local.ht_caps = ht_wide;
    ubyte[64] frame;
    const pos = put_ht_capability(frame[], 0, local);
    WifiRegion region = unknown_region;
    region.limits[1] = 0;
    foreach (direction; [5, 7])
    {
        const end = put_ht_operation(frame[], pos, 8, W.bw_40mhz, false);
        frame[pos + 3] = cast(ubyte)direction;
        const peer = parse_ability(frame[0 .. end]);
        assert(peer.centre40 == (direction == 5 ? 10 : 6));
        assert(station_bandwidth(unknown_region, 0, 8, peer, W.bw_40mhz) == W.bw_40mhz);
        assert(station_bandwidth(region, 0, 8, peer, W.bw_40mhz) == (direction == 5 ? W.bw_20mhz : W.bw_40mhz));
        assert(station_bandwidth(region, 0, 7, peer, W.bw_40mhz) == W.bw_20mhz);
        put_ht_operation(frame[], pos, 8, W.bw_40mhz, false, peer.centre40);
        assert(frame[pos + 3] == direction);
    }
}
