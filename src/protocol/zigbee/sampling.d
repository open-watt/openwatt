module protocol.zigbee.sampling;

version (zigbee):

import urt.endian;
import urt.string;
import urt.variant;
import protocol.zigbee.zcl;

nothrow @nogc:

struct ReportSettings
{
    enum ushort by_type = ushort.max;

    ushort minimum = by_type; // none for a state, 10 seconds for a number
    ushort maximum = 900;
    uint change;
}

bool parse_report(const(char)[] text, out ReportSettings settings)
{
    if (!text.startsWith("report(") || text[$-1] != ')')
        return false;
    auto args = text[7 .. $-1].trim();

    bool number(const(char)[] token, out uint value)
    {
        if (!token.length)
            return false;
        foreach (c; token)
        {
            if (c < '0' || c > '9')
                return false;
            uint digit = c - '0';
            if (value > (uint.max - digit) / 10)
                return false;
            value = value * 10 + digit;
        }
        return true;
    }

    bool interval(out ushort seconds)
    {
        auto token = args.split!' ';
        args = args.trimFront;
        if (token.length < 2)
            return false;
        uint scale = token[$-1] == 's' ? 1 : token[$-1] == 'm' ? 60 : token[$-1] == 'h' ? 3600 : 0;
        uint value;
        if (!scale || !number(token[0 .. $-1], value) || value > 65534 / scale)
            return false;
        seconds = cast(ushort)(value * scale);
        return true;
    }

    return interval(settings.minimum) && interval(settings.maximum) &&
           settings.maximum != 0 && settings.minimum <= settings.maximum &&
           (!args.length || (number(args, settings.change) && settings.change != 0));
}

size_t reporting_record(ubyte[] dst, ushort id, ZCLDataType type, ReportSettings settings)
{
    size_t width;
    if (type >= ZCLDataType.uint8 && type <= ZCLDataType.int64)
    {
        width = (type & 7) + 1;
        uint bits = cast(uint)(width * 8) - (type >= ZCLDataType.int8);
        if (bits < 32 && settings.change >= (1u << bits))
            return 0;
    }
    else if (type == ZCLDataType.single_prec_float || type == ZCLDataType.double_prec_float)
        width = type == ZCLDataType.single_prec_float ? 4 : 8;
    else if (settings.change || !(type == ZCLDataType.boolean || type == ZCLDataType.enum8 ||
             type == ZCLDataType.enum16 || (type >= ZCLDataType.bitmap8 && type <= ZCLDataType.bitmap64)))
        return 0;

    if (dst.length < 8 + width)
        return 0;
    dst[0] = 0;
    dst[1..3] = id.nativeToLittleEndian;
    dst[3] = type;
    ushort minimum = settings.minimum != ReportSettings.by_type ? settings.minimum : width ? 10 : 0;
    dst[4..6] = minimum.nativeToLittleEndian;
    dst[6..8] = settings.maximum.nativeToLittleEndian;
    if (width && set_zcl_value(type, Variant(settings.change ? settings.change : 1u), dst[8..$]) != width)
        return 0;
    return 8 + width;
}

bool unsupported(ZCLStatus status)
{
    switch (status)
    {
        case ZCLStatus.unsupported_attribute, ZCLStatus.unreportable_attribute, ZCLStatus.invalid_data_type,
             ZCLStatus.invalid_value, ZCLStatus.invalid_field, ZCLStatus.unsup_general_command,
             ZCLStatus.unsup_manuf_general_command, ZCLStatus.unsupported_cluster, ZCLStatus.unsup_cluster_command,
             ZCLStatus.unsup_manuf_cluster_command, ZCLStatus.write_only:
            return true;
        default:
            return false;
    }
}

bool reporting_results(const(ubyte)[] msg, const(ushort)[] ids, ZCLStatus[] results)
{
    if (!msg.length || results.length != ids.length)
        return false;
    results[] = ZCLStatus.success;
    if (msg.length == 1)
        return msg[0] == ZCLStatus.success;
    while (msg.length)
    {
        if (msg.length < 4 || msg[0] == ZCLStatus.success || msg[1] != 0)
            return false;
        ushort id = msg[2..4].littleEndianToNative!ushort;
        size_t i;
        while (i < ids.length && ids[i] != id)
            ++i;
        if (i == ids.length || results[i] != ZCLStatus.success)
            return false;
        results[i] = cast(ZCLStatus)msg[0];
        msg = msg[4 .. $];
    }
    return true;
}

unittest
{
    ReportSettings settings;
    foreach (bad; ["report()", "report(10s)", "report(1s 0s)", "report(2s 1s)", "report(1 2)",
                   "report(0s 65535s)", "report(0s 1h 0)", "report(1s 2s 4294967296)", "report(1s 2s 1 2)"])
        assert(!parse_report(bad, settings));
    assert(parse_report("report(10s 15m 1)", settings) && settings == ReportSettings(10, 900, 1));
    ubyte[16] record;
    assert(reporting_record(record[], 1, ZCLDataType.uint24, settings) == 11);
    static immutable ubyte[] expected = [0,1,0,0x22,10,0,0x84,3,1,0,0];
    assert(record[0..11] == expected);
    assert(!reporting_record(record[], 0, ZCLDataType.boolean, settings));
    assert(parse_report("report(0s 1h)", settings));
    assert(reporting_record(record[], 0, ZCLDataType.boolean, settings) == 8);
    assert(!reporting_record(record[], 0, ZCLDataType.unknown, settings));

    // every press of a switch is reported, while a number keeps its distance unless told otherwise
    ushort minimum(ZCLDataType type, ReportSettings settings)
    {
        assert(reporting_record(record[], 0, type, settings));
        return record[4..6].littleEndianToNative!ushort;
    }
    foreach (state; [ZCLDataType.boolean, ZCLDataType.enum8, ZCLDataType.bitmap16])
        assert(minimum(state, ReportSettings.init) == 0 && minimum(state, ReportSettings(5, 900)) == 5);
    assert(minimum(ZCLDataType.uint8, ReportSettings.init) == 10 && minimum(ZCLDataType.uint8, ReportSettings(0, 900)) == 0);
    assert(reporting_record(record[], 0, ZCLDataType.single_prec_float, settings) == 12);
    assert(record[8..12].littleEndianToNative!uint == 0x3f800000);
    assert(!reporting_record(record[], 0, ZCLDataType.uint8, ReportSettings(1, 30, 256)));
    static immutable ushort[] ids = [0,4,7];
    static immutable ubyte[] partial = [0x8c,0,4,0];
    ZCLStatus[3] results;
    assert(reporting_results(partial, ids, results[]));
    assert(results[0] == ZCLStatus.success && unsupported(results[1]) && results[2] == ZCLStatus.success);
    assert(!reporting_results(partial[0..3], ids, results[]));
}
