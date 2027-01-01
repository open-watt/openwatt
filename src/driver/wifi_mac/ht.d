/// 802.11n, 802.11ac and WMM elements.
module driver.wifi_mac.ht;

import urt.driver.wifi : WifiBandwidth;
import urt.driver.wifi_radio;

nothrow @nogc:

Ability parse_ability(scope const(ubyte)[] elements) pure
{
    Ability found;
    found.vht_receive = found.vht_send = 0xffff;
    const wmm = find_wmm(elements), caps = find_element(elements, 45);
    found.wmm = wmm.length != 0;
    if (caps.length < 26)
        return found;
    found.ht = found.wmm = true;
    found.ht_caps = read16(caps, 0);
    found.ampdu = caps[2];
    found.ht_rates = caps[3 .. 5];
    const operation = find_element(elements, 61);
    const wide = (found.ht_caps & ht_wide) != 0;
    if (wide && operation.length > 1 && (operation[1] & 4))
    {
        found.primary = operation[0];
        const direction = operation[1] & 3;
        if (direction == 1 && found.primary <= 251)
            found.centre40 = cast(ubyte)(found.primary + 2);
        else if (direction == 3 && found.primary > 4)
            found.centre40 = cast(ubyte)(found.primary - 2);
    }
    if (wide && (!operation.length || found.centre40))
        found.width = WifiBandwidth.bw_40mhz;

    const fast = find_element(elements, 191), fast_operation = find_element(elements, 192);
    if (fast.length < 12)
        return found;
    found.vht = true;
    found.vht_caps = read16(fast, 0) | read16(fast, 2) << 16;
    found.vht_receive = read16(fast, 4);
    found.vht_receive_rate = read16(fast, 6) & 0x1fff;
    found.vht_send = read16(fast, 8);
    found.vht_send_rate = read16(fast, 10) & 0x1fff;
    if (found.centre40 && fast_operation.length >= 5 && fast_operation[0] == 1)
        found.centre80 = fast_operation[1];
    if (!operation.length || found.centre80)
        found.width = WifiBandwidth.bw_80mhz;
    // A client can ask for less than it is capable of.
    const mode = find_element(elements, 199);
    if (mode.length && !(mode[0] & 0x80) && (mode[0] & 3) < found.width)
        found.width = cast(WifiBandwidth)(mode[0] & 3);
    return found;
}

// The widest a channel allows, up to a limit. The 40 and 80 MHz blocks of 5 GHz are fixed; on 2.4 GHz the second half goes wherever there is room.
WifiBandwidth fit_width(ubyte channel, WifiBandwidth limit) pure
{
    if (limit > WifiBandwidth.bw_80mhz)
        limit = WifiBandwidth.bw_80mhz;
    if (channel == 165 || channel == 14)
        return WifiBandwidth.bw_20mhz;
    return channel < 36 && limit > WifiBandwidth.bw_40mhz ? WifiBandwidth.bw_40mhz : limit;
}

size_t put_ht_capability(ubyte[] dst, size_t p, ref const Ability own)
{
    dst[p .. p + 28] = 0;
    dst[p] = 45;
    dst[p + 1] = 26;
    dst[p + 2] = cast(ubyte)own.ht_caps;
    dst[p + 3] = cast(ubyte)(own.ht_caps >> 8);
    dst[p + 4] = own.ampdu;
    dst[p + 5 .. p + 7] = own.ht_rates;
    dst[p + 17] = 1;
    return p + 28;
}

size_t put_ht_operation(ubyte[] dst, size_t p, ubyte channel, WifiBandwidth width, bool mixed, ubyte centre = 0)
{
    dst[p .. p + 24] = 0;
    dst[p] = 61;
    dst[p + 1] = 22;
    dst[p + 2] = channel;
    if (width != WifiBandwidth.bw_20mhz)
        dst[p + 3] = (width == WifiBandwidth.bw_40mhz && centre ? centre : centre_channel(channel, WifiBandwidth.bw_40mhz)) > channel ? 5 : 7;
    dst[p + 4] = mixed ? 3 : 0;
    return p + 24;
}

size_t put_vht_capability(ubyte[] dst, size_t p, ref const Ability own)
{
    dst[p] = 191;
    dst[p + 1] = 12;
    foreach (i; 0 .. 4)
        dst[p + 2 + i] = cast(ubyte)(own.vht_caps >> i * 8);
    const ushort[4] rates = [own.vht_receive, own.vht_receive_rate, own.vht_send, own.vht_send_rate];
    foreach (i, rate; rates)
    {
        dst[p + 6 + i * 2] = cast(ubyte)rate;
        dst[p + 7 + i * 2] = cast(ubyte)(rate >> 8);
    }
    return p + 14;
}

size_t put_vht_operation(ubyte[] dst, size_t p, ubyte channel, WifiBandwidth width)
{
    const wide = width >= WifiBandwidth.bw_80mhz;
    // Every client has to manage one stream at up to MCS 7.
    const ubyte[7] element = [192, 5, wide ? 1 : 0, wide ? centre_channel(channel, WifiBandwidth.bw_80mhz) : 0, 0, 0xfc, 0xff];
    dst[p .. p + 7] = element;
    return p + 7;
}

// A network states the access parameters its clients use; a client only says that it follows them.
size_t put_wmm(ubyte[] dst, size_t p, bool network)
{
    static immutable ubyte[26] parameters = [221, 24, 0x00, 0x50, 0xf2, 2, 1, 1, 0, 0, 0x03, 0xa4, 0, 0, 0x27, 0xa4, 0, 0, 0x42, 0x43, 0x5e, 0, 0x62, 0x32, 0x2f, 0];
    static immutable ubyte[9] information = [221, 7, 0x00, 0x50, 0xf2, 2, 0, 1, 0];
    const element = network ? parameters[] : information[];
    dst[p .. p + element.length] = element[];
    return p + element.length;
}

const(ubyte)[] find_element(return scope const(ubyte)[] elements, ubyte id) pure
{
    while (elements.length >= 2)
    {
        const size_t end = 2 + elements[1];
        if (end > elements.length)
            break;
        if (elements[0] == id)
            return elements[2 .. end];
        elements = elements[end .. $];
    }
    return null;
}

private:

const(ubyte)[] find_wmm(return scope const(ubyte)[] elements) pure
{
    static immutable ubyte[4] microsoft = [0x00, 0x50, 0xf2, 2];
    while (elements.length >= 2)
    {
        const size_t end = 2 + elements[1];
        if (end > elements.length)
            break;
        if (elements[0] == 221 && end >= 9 && elements[2 .. 6] == microsoft && elements[6] < 2)
            return elements[2 .. end];
        elements = elements[end .. $];
    }
    return null;
}

ushort read16(scope const(ubyte)[] bytes, size_t at) pure
    => cast(ushort)(bytes[at] | bytes[at + 1] << 8);

unittest
{
    assert(fit_width(165, WifiBandwidth.bw_80mhz) == WifiBandwidth.bw_20mhz);
    assert(fit_width(6, WifiBandwidth.bw_80mhz) == WifiBandwidth.bw_40mhz);
    assert(fit_width(36, WifiBandwidth.bw_160mhz) == WifiBandwidth.bw_80mhz);

    Ability own;
    own.ht_caps = ht_wide | ht_short_guard_20;
    own.ampdu = 0x1b;
    own.ht_rates[] = 0xff;
    own.vht_caps = 0x0391_0132;
    own.vht_receive = own.vht_send = 0xfffa;

    // A network at each width reads back as that width, and a client as the widest it takes.
    foreach (width; [WifiBandwidth.bw_20mhz, WifiBandwidth.bw_40mhz, WifiBandwidth.bw_80mhz])
    {
        ubyte[128] dst;
        size_t p = put_ht_capability(dst[], 0, own);
        p = put_ht_operation(dst[], p, 40, width, true);
        p = put_vht_capability(dst[], p, own);
        p = put_vht_operation(dst[], p, 40, width);
        p = put_wmm(dst[], p, true);
        const found = parse_ability(dst[0 .. p]);
        assert(found.wmm && found.ht && found.vht && found.width == width);
        assert(found.ht_caps == own.ht_caps && found.ampdu == 0x1b && found.ht_rates == own.ht_rates);
        assert(found.vht_caps == own.vht_caps && found.vht_receive == 0xfffa && found.vht_send == 0xfffa);
        foreach (n; 0 .. p)
            cast(void)parse_ability(dst[0 .. n]);
    }

    ubyte[64] dst;
    size_t p = put_ht_capability(dst[], 0, own);
    assert(parse_ability(dst[0 .. p]).width == WifiBandwidth.bw_40mhz);
    p = put_vht_capability(dst[], p, own);
    assert(parse_ability(dst[0 .. p]).width == WifiBandwidth.bw_80mhz);
    static immutable ubyte[3] narrow = [199, 1, 0];
    dst[p .. p + 3] = narrow;
    assert(parse_ability(dst[0 .. p + 3]).width == WifiBandwidth.bw_20mhz);

    p = put_wmm(dst[], 0, false);
    const old = parse_ability(dst[0 .. p]);
    assert(old.wmm && !old.ht && !old.vht);
    assert(!parse_ability(null).wmm);
}
