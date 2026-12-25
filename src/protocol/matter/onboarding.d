// The setup code printed on a device, as digits or in its QR code.
module protocol.matter.onboarding;

version (matter):

nothrow @nogc:


struct SetupCode
{
    uint passcode;
    ushort discriminator;
    bool short_discriminator;   // only the top 4 of its 12 bits are known
}

bool parse_setup_code(const(char)[] text, out SetupCode code)
{
    if (!(text.length > 3 && text[0 .. 3] == "MT:" ? parse_qr(text[3 .. $], code) : parse_digits(text, code)))
        return false;
    // these are too easy to guess, and devices may not use them
    return code.passcode && code.passcode <= 99_999_998 && code.passcode % 11_111_111 != 0 &&
           code.passcode != 12_345_678 && code.passcode != 87_654_321;
}


private:

bool parse_digits(const(char)[] text, out SetupCode code)
{
    ubyte[21] digits = 0;
    size_t n = 0;
    foreach (c; text)
    {
        if (c == '-' || c == ' ')
            continue;
        if (c < '0' || c > '9' || n == digits.length)
            return false;
        digits[n++] = cast(ubyte)(c - '0');
    }
    // the long form adds the vendor and product
    if (n != (digits[0] & 4 ? 21 : 11) || digits[0] > 7)
        return false;

    // Verhoeff's check digit
    uint check = 0;
    foreach (i; 0 .. n)
    {
        uint d = digits[n - 1 - i];
        foreach (_; 0 .. i & 7)
            d = verhoeff_step[d];
        check = check < 5 ? (d < 5 ? (check + d) % 5 : 5 + (check + d) % 5)
                          : (d < 5 ? 5 + (check - d) % 5 : (check - d + 5) % 5);
    }
    if (check)
        return false;

    const uint middle = decimal(digits[1 .. 6]), high = decimal(digits[6 .. 10]);
    if (middle > 0xFFFF || high > 0x1FFF)
        return false;
    code.discriminator = cast(ushort)((digits[0] & 3) << 2 | middle >> 14);
    code.short_discriminator = true;
    code.passcode = middle & 0x3FFF | high << 14;
    return true;
}

bool parse_qr(const(char)[] text, out SetupCode code)
{
    // Five characters carry three bytes, and the last four or two carry the rest. The fields we use end at bit 84.
    ubyte[12] bytes = 0;
    size_t n = 0;
    while (text.length)
    {
        const size_t chunk = text.length < 5 ? text.length : 5;
        if (chunk & 1 && chunk != 5)
            return false;
        uint value = 0;
        foreach_reverse (c; text[0 .. chunk])
        {
            const uint v = c >= '0' && c <= '9' ? c - '0' : c >= 'A' && c <= 'Z' ? c - 'A' + 10 : c == '-' ? 36 : c == '.' ? 37 : 38;
            if (v == 38)
                return false;
            value = value * 38 + v;
        }
        foreach (_; 0 .. chunk == 5 ? 3 : chunk / 2)
        {
            if (n < bytes.length)
                bytes[n] = cast(ubyte)value;
            ++n;
            value >>= 8;
        }
        text = text[chunk .. $];
    }
    if (n < 11 || bytes[0] & 7)
        return false;
    // version 3 bits, vendor 16, product 16, flow 2, discovery 8, discriminator 12, passcode 27
    code.discriminator = cast(ushort)((bytes[5] >> 5 | bytes[6] << 3 | bytes[7] << 11) & 0xFFF);
    code.passcode = (bytes[7] >> 1 | bytes[8] << 7 | bytes[9] << 15 | bytes[10] << 23) & 0x7FF_FFFF;
    return true;
}

uint decimal(const(ubyte)[] digits) pure
{
    uint r = 0;
    foreach (d; digits)
        r = r * 10 + d;
    return r;
}

static immutable ubyte[10] verhoeff_step = [1, 5, 7, 6, 2, 8, 3, 0, 9, 4];


unittest
{
    // the Matter project's sample device
    SetupCode code;
    assert(parse_setup_code("3497-011-2332", code));
    assert(code.passcode == 20202021 && code.short_discriminator && code.discriminator == 3840 >> 8);
    assert(parse_setup_code("MT:Y.K9042C00KA0648G00", code));
    assert(code.passcode == 20202021 && !code.short_discriminator && code.discriminator == 3840);

    // every single wrong digit, and every swap of two different neighbours, is caught
    char[11] text = "34970112332";
    foreach (i; 0 .. text.length)
    {
        const char right = text[i];
        foreach (char c; '0' .. '9' + 1)
        {
            text[i] = c;
            assert(parse_setup_code(text, code) == (c == right));
        }
        text[i] = right;
        if (i && text[i - 1] != right)
        {
            text[i] = text[i - 1];
            text[i - 1] = right;
            assert(!parse_setup_code(text, code));
            text[i - 1] = text[i];
            text[i] = right;
        }
    }
    foreach (bad; ["", "3497011233", "349701123320", "MT:", "MT:Y.K9042C00KA0648G0", "MT:Y.K9042C00KA0648g00", "MT:Y.K9042"])
        assert(!parse_setup_code(bad, code));
}
