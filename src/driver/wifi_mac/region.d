/**
 * Wi-Fi channel and power limits by country, from the Linux wireless-regdb.
 *
 * Copyright (c) 2008, Luis R. Rodriguez <mcgrof@gmail.com>
 * Copyright (c) 2008, Johannes Berg <johannes@sipsolutions.net>
 * Copyright (c) 2008, Michael Green <Michael.Green@Atheros.com>
 *
 * Permission to use, copy, modify, and/or distribute this software for any
 * purpose with or without fee is hereby granted, provided that the above
 * copyright notice and this permission notice appear in all copies.
 *
 * THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
 * WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
 * MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
 * ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
 * WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
 * ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
 * OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
 */
module driver.wifi_mac.region;

import urt.driver.wifi_radio : WifiChannelLimit, WifiRegion, WifiRegulator;

nothrow @nogc:

// For when no country is set: what nearly every country allows.
immutable WifiRegion unknown_region = WifiRegion(WifiRegulator.etsi, [13, 13 | quiet, 13, 13 | quiet, 13 | quiet, 13 | quiet, 13 | quiet, 13 | quiet, 13 | quiet, 13 | quiet]);

// A template, like the table, so that only images which use them hold the strings.
bool find_wifi_region()(ref const ubyte[2] country, ref WifiRegion region) pure
{
    foreach (ref entry; regions!())
    {
        for (size_t i = 0; i < entry.countries.length; i += 2)
        {
            if (entry.countries[i] == country[0] && entry.countries[i + 1] == country[1])
            {
                region = WifiRegion(entry.regulator, entry.limits);
                return true;
            }
        }
    }
    return false;
}

private:

alias quiet = WifiRegion.quiet;

struct Region
{
    WifiRegulator regulator;
    ubyte[10] limits;
    string countries;
}

// From db.txt, SHA-256 a20b42ac..5f67b3, with powers above 20 dBm cut to 20.
// Limits are for channels 1-11, 12-13, 36-48, 52-64, 100-116, 120-128, 132-140, 144, 149-161 and 165.
immutable Region[39] regions() = [
    Region(WifiRegulator.etsi, [20, 20, 20, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 13 | quiet, 13, 13], "ADALATBABEBGCHCYCZDEDKEEESFIFRGEGRHRHUIEILISITLILTLULVMCMDMEMKMTNLNOPFPLPTROSESISKWFZA"),
    Region(WifiRegulator.etsi, [20, 20, 20, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 0, 0, 0], "AFAIANAWBLBTETFOGFGIGLGPIMIRKHLSMFMQMRMWPMRESASMSRTDTRVAVCWSYTZW"),
    Region(WifiRegulator.fcc, [20, 20, 17, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20, 20], "AEARBFCFCICOGHHNJMLBMXPEPGRWSNTHTTVU"),
    Region(WifiRegulator.fcc, [20, 20, 20, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20, 20], "BNBRBSCACRCXKYMNMOMUPHPYSGTCTWUGVN"),
    Region(WifiRegulator.fcc, [20, 0, 20, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20, 20], "ASBMFMHTMHMPNIPWUSVI"),
    Region(WifiRegulator.etsi, [20, 20, 20, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20, 20], "GBGYHKINIQJOKZNZUA"),
    Region(WifiRegulator.etsi, [20, 20, 20, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet], "BWLKNAOMQARSSYTZ"),
    Region(WifiRegulator.etsi, [20, 20, 20, 20 | quiet, 0, 0, 0, 0, 0, 0], "EGMATNUZ"),
    Region(WifiRegulator.fcc, [20, 20, 20, 20 | quiet, 0, 0, 0, 0, 20, 20], "BBCNUYVE"),
    Region(WifiRegulator.fcc, [20, 0, 17, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20, 20], "GDGUPR"),
    Region(WifiRegulator.etsi, [20, 20, 20, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 0, 20, 0], "KNLC"),
    Region(WifiRegulator.etsi, [20, 20, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet], "BHTG"),
    Region(WifiRegulator.fcc, [20, 0, 17, 20 | quiet, 0, 0, 0, 0, 20, 20], "DMDO"),
    Region(WifiRegulator.mkk, [20, 20, 0, 0, 0, 0, 0, 0, 20, 20], "BDBZ"),
    Region(WifiRegulator.mkk, [20, 20, 20, 20 | quiet, 0, 0, 0, 0, 20, 20], "CLNP"),
    Region(WifiRegulator.etsi, [20, 20, 0, 0, 0, 0, 0, 0, 0, 0], "YE"),
    Region(WifiRegulator.etsi, [20, 20, 0, 0, 0, 0, 0, 0, 20, 20], "PK"),
    Region(WifiRegulator.etsi, [20, 20, 0, 20 | quiet, 0, 0, 0, 0, 20, 20], "NG"),
    Region(WifiRegulator.etsi, [20, 20, 16, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet], "SX"),
    Region(WifiRegulator.etsi, [20, 20, 17, 17 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet], "KE"),
    Region(WifiRegulator.etsi, [20, 20, 18, 18 | quiet, 0, 0, 0, 0, 0, 0], "AZ"),
    Region(WifiRegulator.etsi, [20, 20, 20, 20, 0, 0, 0, 0, 20, 0], "ID"),
    Region(WifiRegulator.etsi, [20, 20, 20, 20, 0, 0, 20, 20, 20, 20], "RU"),
    Region(WifiRegulator.etsi, [20, 20, 20, 20, 20, 20, 20, 20, 20, 20], "GT"),
    Region(WifiRegulator.etsi, [20, 20, 20, 17 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 0], "KW"),
    Region(WifiRegulator.etsi, [20, 20, 20, 20 | quiet, 0, 0, 0, 0, 20, 20], "MV"),
    Region(WifiRegulator.etsi, [20, 20, 20, 20 | quiet, 0, 0, 20 | quiet, 0, 0, 0], "BY"),
    Region(WifiRegulator.etsi, [20, 20, 20, 20 | quiet, 20 | quiet, 0, 20 | quiet, 20 | quiet, 20, 20], "AU"),
    Region(WifiRegulator.etsi, [20, 20, 17 | quiet, 17 | quiet, 17 | quiet, 17 | quiet, 17 | quiet, 17 | quiet, 17 | quiet, 17 | quiet], "AM"),
    Region(WifiRegulator.fcc, [20, 20, 17, 20 | quiet, 0, 0, 0, 0, 20, 20], "SV"),
    Region(WifiRegulator.fcc, [20, 20, 20, 20, 20, 20, 20, 20, 20, 20], "PA"),
    Region(WifiRegulator.fcc, [20, 20, 20, 20 | quiet, 20 | quiet, 20 | quiet, 0, 0, 20, 20], "MY"),
    Region(WifiRegulator.fcc, [20, 20, 16 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20, 20], "EC"),
    Region(WifiRegulator.fcc, [20, 20, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20, 20], "CU"),
    Region(WifiRegulator.mkk, [20, 20, 0, 20 | quiet, 0, 0, 0, 0, 20, 20], "BO"),
    Region(WifiRegulator.mkk, [20, 20, 17, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20, 20], "KR"),
    Region(WifiRegulator.mkk, [20, 20, 20, 20 | quiet, 20 | quiet, 0, 0, 0, 20, 0], "KP"),
    Region(WifiRegulator.mkk, [20, 20, 20, 20 | quiet, 20 | quiet, 20 | quiet, 0, 0, 0, 0], "DZ"),
    Region(WifiRegulator.mkk, [20, 20, 20, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 20 | quiet, 0, 0], "JP"),
];

unittest
{
    WifiRegion region;
    static immutable ubyte[2] us = ['U', 'S'], de = ['D', 'E'], jp = ['J', 'P'], au = ['A', 'U'], ru = ['R', 'U'], none = [0, 0], lower = ['u', 's'];

    assert(find_wifi_region(us, region) && region.regulator == WifiRegulator.fcc);
    assert(region.limit(11) == WifiChannelLimit(20, false) && region.limit(12).dbm == 0);
    assert(region.limit(52).quiet && !region.limit(165).quiet);

    assert(find_wifi_region(de, region) && region.regulator == WifiRegulator.etsi);
    assert(region.limit(13) == WifiChannelLimit(20, false) && region.limit(149) == WifiChannelLimit(13, false));

    assert(find_wifi_region(jp, region) && region.regulator == WifiRegulator.mkk);
    assert(region.limit(140).dbm == 20 && region.limit(149).dbm == 0);

    assert(find_wifi_region(au, region) && region.limit(116).dbm == 20 && region.limit(120).dbm == 0 && region.limit(132).dbm == 20);
    assert(find_wifi_region(ru, region) && region.limit(1).dbm == 20 && region.limit(100).dbm == 0);

    assert(!find_wifi_region(none, region) && !find_wifi_region(lower, region));
    assert(unknown_region.limit(48) == WifiChannelLimit(13, false) && unknown_region.limit(149).quiet);

    size_t countries;
    foreach (ref entry; regions!())
        countries += entry.countries.length / 2;
    assert(countries == 182);
}
