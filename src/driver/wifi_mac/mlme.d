// 802.11 management frames for drivers whose firmware leaves joining to the host.
module driver.wifi_mac.mlme;

public import urt.driver.wifi_radio : management_header;
import driver.wifi_mac.ht : find_element, parse_ability;
import urt.driver.wifi_radio : Ability;
import urt.driver.wpa : wpa2_psk_ccmp_rsn_ie;
import urt.driver.wpa.beacon : beacon_extended_rates, beacon_rates;

nothrow @nogc:

enum Subtype : ubyte
{
    assoc_request = 0x00,
    assoc_response = 0x10,
    reassoc_request = 0x20,
    reassoc_response = 0x30,
    probe_request = 0x40,
    probe_response = 0x50,
    beacon = 0x80,
    disassoc = 0xa0,
    auth = 0xb0,
    deauth = 0xc0,
}

struct Bss
{
    ubyte[6] bssid;
    ubyte[32] ssid;
    ubyte ssid_length, channel, dtim_period, rate_count;
    ushort interval, capability;
    ubyte[16] rates;
    bool privacy, wpa2_psk, wpa3_psk, pmf_required;
    Ability ability;
}

struct AssocRequest
{
    const(ubyte)[] ssid;
    ubyte[16] rates;
    ubyte rate_count;
    ushort capability;
    bool wpa2_psk;
    Ability ability;
}

bool parse_bss(scope const(ubyte)[] frame, ref Bss bss) pure
{
    if (frame.length < management_header + 12)
        return false;
    const subtype = frame[0];
    if (subtype != Subtype.beacon && subtype != Subtype.probe_response)
        return false;
    const elements = frame[management_header + 12 .. $];
    const ssid = find_element(elements, 0);
    if (ssid.length > 32)
        return false;
    bss = Bss.init;
    bss.bssid = frame[16 .. 22];
    bss.interval = read16(frame, management_header + 8);
    bss.capability = read16(frame, management_header + 10);
    bss.privacy = (bss.capability & 0x10) != 0;
    bss.ssid[0 .. ssid.length] = ssid[];
    bss.ssid_length = cast(ubyte)ssid.length;
    const parameter = find_element(elements, 3), operation = find_element(elements, 61), traffic = find_element(elements, 5);
    if (parameter.length)
        bss.channel = parameter[0];
    else if (operation.length)
        bss.channel = operation[0];
    if (traffic.length > 1)
        bss.dtim_period = traffic[1];
    collect_rates(elements, bss.rates, bss.rate_count);
    bss.ability = parse_ability(elements);
    parse_rsn(find_element(elements, 48), bss.wpa2_psk, bss.wpa3_psk, bss.pmf_required);
    return true;
}

bool parse_assoc_request(scope return const(ubyte)[] frame, ref AssocRequest request) pure
{
    const size_t fixed = frame.length && frame[0] == Subtype.reassoc_request ? 10 : 4;
    if (frame.length < management_header + fixed)
        return false;
    const elements = frame[management_header + fixed .. $];
    request = AssocRequest.init;
    request.capability = read16(frame, management_header);
    request.ssid = find_element(elements, 0);
    collect_rates(elements, request.rates, request.rate_count);
    request.ability = parse_ability(elements);
    bool sae, pmf;
    parse_rsn(find_element(elements, 48), request.wpa2_psk, sae, pmf);
    return request.ssid.length <= 32 && request.rate_count;
}

// Accepts CCMP for both ciphers only, which is all the shared WPA code speaks.
bool parse_rsn(scope const(ubyte)[] rsn, out bool wpa2_psk, out bool wpa3_psk, out bool pmf_required) pure
{
    static bool suite(scope const(ubyte)[] at, ubyte type)
        => at[0] == 0x00 && at[1] == 0x0f && at[2] == 0xac && at[3] == type;

    if (rsn.length < 8 || read16(rsn, 0) != 1 || !suite(rsn[2 .. 6], 4))
        return false;
    size_t at = 6;
    bool ccmp;
    foreach (list; 0 .. 2)
    {
        if (at + 2 > rsn.length)
            return false;
        const size_t count = read16(rsn, at);
        at += 2;
        if (count * 4 > rsn.length - at)
            return false;
        foreach (i; 0 .. count)
        {
            const entry = rsn[at + i * 4 .. at + i * 4 + 4];
            if (!list)
                ccmp |= suite(entry, 4);
            else if (suite(entry, 2))
                wpa2_psk = true;
            else if (suite(entry, 8))
                wpa3_psk = true;
        }
        at += count * 4;
    }
    if (at + 2 <= rsn.length)
        pmf_required = (rsn[at] & 0x40) != 0;
    if (!ccmp)
        wpa2_psk = wpa3_psk = false;
    return ccmp;
}

size_t build_header(ubyte[] dst, Subtype subtype, ref const ubyte[6] to, ref const ubyte[6] from, ref const ubyte[6] bssid)
{
    dst[0 .. 4] = 0;
    dst[0] = subtype;
    dst[4 .. 10] = to;
    dst[10 .. 16] = from;
    dst[16 .. 22] = bssid;
    dst[22 .. 24] = 0;
    return management_header;
}

size_t build_auth(ubyte[] dst, ref const ubyte[6] to, ref const ubyte[6] from, ref const ubyte[6] bssid, ushort sequence, ushort status)
{
    size_t p = build_header(dst, Subtype.auth, to, from, bssid);
    p = put16(dst, p, 0);
    p = put16(dst, p, sequence);
    return put16(dst, p, status);
}

// Deauthentication and disassociation share one layout.
size_t build_leave(ubyte[] dst, Subtype subtype, ref const ubyte[6] to, ref const ubyte[6] from, ref const ubyte[6] bssid, ushort reason)
    => put16(dst, build_header(dst, subtype, to, from, bssid), reason);

size_t build_assoc_request(ubyte[] dst, ref const ubyte[6] from, ref const Bss bss, bool secured)
{
    size_t p = build_header(dst, Subtype.assoc_request, bss.bssid, from, bss.bssid);
    p = put16(dst, p, cast(ushort)(1 | (secured ? 0x10 : 0) | bss.capability & 0x420));
    p = put16(dst, p, 10);
    dst[p++] = 0;
    dst[p++] = bss.ssid_length;
    dst[p .. p + bss.ssid_length] = bss.ssid[0 .. bss.ssid_length];
    p += bss.ssid_length;
    p = put_rates(dst, p, bss.channel);
    if (secured)
    {
        dst[p .. p + wpa2_psk_ccmp_rsn_ie.length] = wpa2_psk_ccmp_rsn_ie;
        p += wpa2_psk_ccmp_rsn_ie.length;
    }
    return p;
}

size_t build_assoc_response(ubyte[] dst, bool again, ref const ubyte[6] to, ref const ubyte[6] ap, bool secured, ubyte channel, ushort status, ushort aid)
{
    size_t p = build_header(dst, again ? Subtype.reassoc_response : Subtype.assoc_response, to, ap, ap);
    p = put16(dst, p, cast(ushort)(1 | (channel > 14 ? 0 : 0x20) | (secured ? 0x10 : 0)));
    p = put16(dst, p, status);
    p = put16(dst, p, status ? 0 : cast(ushort)(0xc000 | aid));
    return put_rates(dst, p, channel);
}

size_t build_probe_request(ubyte[] dst, ref const ubyte[6] from, scope const(ubyte)[] ssid, ubyte channel)
{
    static immutable ubyte[6] everyone = 0xff;
    size_t p = build_header(dst, Subtype.probe_request, everyone, from, everyone);
    dst[p++] = 0;
    dst[p++] = cast(ubyte)ssid.length;
    dst[p .. p + ssid.length] = ssid[];
    return put_rates(dst, p + ssid.length, channel);
}

private:

size_t put_rates(ubyte[] dst, size_t p, ubyte channel)
{
    const rates = beacon_rates(channel);
    dst[p++] = 1;
    dst[p++] = rates.length;
    dst[p .. p + rates.length] = rates;
    p += rates.length;
    if (channel > 14)
        return p;
    dst[p++] = 50;
    dst[p++] = beacon_extended_rates.length;
    dst[p .. p + beacon_extended_rates.length] = beacon_extended_rates;
    return p + beacon_extended_rates.length;
}

ushort read16(scope const(ubyte)[] bytes, size_t at) pure
    => cast(ushort)(bytes[at] | bytes[at + 1] << 8);

size_t put16(ubyte[] dst, size_t p, ushort value)
{
    dst[p] = cast(ubyte)value;
    dst[p + 1] = cast(ubyte)(value >> 8);
    return p + 2;
}

void collect_rates(scope const(ubyte)[] elements, ref ubyte[16] rates, ref ubyte count) pure
{
    static immutable ubyte[2] ids = [1, 50];
    foreach (id; ids)
    {
        foreach (rate; find_element(elements, id))
        {
            // Values from 122 up name required features.
            if (count < rates.length && (rate & 0x7f) && (rate & 0x7f) <= 108)
                rates[count++] = rate & 0x7f;
        }
    }
}

unittest
{
    import urt.driver.wpa.beacon : build_beacon_head, build_beacon_tail;

    static immutable ubyte[6] ap = [2, 0, 0, 0, 0, 1], sta = [2, 0, 0, 0, 0, 2];
    ubyte[256] frame;

    foreach (ubyte channel; [ubyte(6), ubyte(36)])
    {
        size_t size = build_beacon_head!true(frame[], ap, "net", channel, true);
        static immutable ubyte[6] traffic = [5, 4, 0, 3, 0, 0];
        frame[size .. size + 6] = traffic;
        size += 6;
        size += build_beacon_tail(frame[size .. $], true, channel);
        Bss bss;
        assert(parse_bss(frame[0 .. size], bss));
        assert(bss.bssid == ap && bss.ssid[0 .. bss.ssid_length] == cast(const(ubyte)[])"net");
        assert(bss.channel == channel && bss.interval == 100 && bss.dtim_period == 3);
        assert(bss.privacy && bss.wpa2_psk && !bss.wpa3_psk && !bss.pmf_required);
        assert(bss.rate_count == (channel > 14 ? 8 : 12));
        foreach (rate; bss.rates[0 .. bss.rate_count])
            assert(channel < 15 || rate >= 12);

        // The station's request parses at the other end.
        size = build_assoc_request(frame[], sta, bss, true);
        AssocRequest request;
        assert(parse_assoc_request(frame[0 .. size], request));
        assert(request.ssid == cast(const(ubyte)[])"net" && request.wpa2_psk);
        assert(request.rate_count == bss.rate_count);
        assert(frame[4 .. 10] == ap && frame[10 .. 16] == sta);

        // The reply names the band's own rates, and short slot time only where there is a choice.
        size = build_assoc_response(frame[], false, sta, ap, true, channel, 0, 3);
        const rates = beacon_rates(channel);
        assert(frame[24] == (channel > 14 ? 0x11 : 0x31) && frame[30] == 1 && frame[32 .. 32 + rates.length] == rates);
        assert(size == 32 + rates.length + (channel > 14 ? 0 : 2 + beacon_extended_rates.length));
        size = build_assoc_request(frame[], sta, bss, true);

        // No truncation reads past the end or invents a network name.
        foreach (n; 0 .. size)
        {
            if (parse_assoc_request(frame[0 .. n], request))
                assert(request.ssid.length == 3 || !request.ssid.length);
        }
    }

    size_t size = build_auth(frame[], sta, ap, ap, 2, 0);
    static immutable ubyte[6] body_ = [0, 0, 2, 0, 0, 0];
    assert(size == 30 && frame[0] == 0xb0 && frame[24 .. 30] == body_);

    size = build_assoc_response(frame[], false, sta, ap, true, 6, 0, 3);
    assert(frame[0] == 0x10 && frame[26] == 0 && frame[28] == 3 && frame[29] == 0xc0);
    size = build_assoc_response(frame[], true, sta, ap, true, 6, 17, 3);
    assert(frame[0] == 0x30 && frame[26] == 17 && frame[28] == 0 && frame[29] == 0);

    // A cut-short element list and a TKIP-only network are both refused.
    bool psk, sae, pmf;
    static immutable ubyte[20] tkip = [1, 0, 0, 0x0f, 0xac, 2, 1, 0, 0, 0x0f, 0xac, 2, 1, 0, 0, 0x0f, 0xac, 2, 0, 0];
    assert(!parse_rsn(tkip[], psk, sae, pmf) && !psk);
    foreach (n; 0 .. 18)
        assert(!parse_rsn(wpa2_psk_ccmp_rsn_ie[2 .. 2 + n], psk, sae, pmf) || !psk);
    assert(parse_rsn(wpa2_psk_ccmp_rsn_ie[2 .. $], psk, sae, pmf) && psk && !pmf);
}
