module protocol.zigbee.zcl;

version (zigbee):

import urt.endian;
import urt.variant;

nothrow @nogc:

//
// ZCL spec here: https://zigbeealliance.org/wp-content/uploads/2019/12/07-5123-06-zigbee-cluster-library-specification.pdf
//

enum ZCLControlFlags : ubyte
{
    frame_type_mask = 0x3,
    frame_type_global = 0x0,
    frame_type_cluster = 0x1,

    manufacturer_specific = 0x4,
    response = 0x8,
    disable_default_response = 0x10,
}

enum ZCLCommand : ushort
{
    read_attributes = 0x00,                     // [ u16: attr_id, ... ]
    read_attributes_response = 0x01,
    write_attributes = 0x02,
    write_attributes_undivided = 0x03,
    write_attributes_response = 0x04,
    write_attributes_no_response = 0x05,
    configure_reporting = 0x06,
    configure_reporting_response = 0x07,
    read_reporting_configuration = 0x08,
    read_reporting_configuration_response = 0x09,
    report_attributes = 0x0a,
    default_response = 0x0b,
    discover_attributes = 0x0c,
    discover_attributes_response = 0x0d,
    read_attributes_structured = 0x0e,
    write_attributes_structured = 0x0f,
    write_attributes_structured_response = 0x10,
    discover_commands_received = 0x11,
    discover_commands_received_response = 0x12,
    discover_commands_generated = 0x13,
    discover_commands_generated_response = 0x14,
    discover_attributes_extended = 0x15,
    discover_attributes_extended_response = 0x16,

    // Cluster-local commands can be defined starting from 0x4000

    // Cluster 0: basic
    factory_reset = 0x4000,

    // Cluster 6: onoff
    onoff_off = 0x4000,
    onoff_on = 0x4001,
    onoff_toggle = 0x4002,
    onoff_off_with_effect = 0x4040,             // [ u8: effect_id, u8: effect_variant ]
    onoff_on_with_recall_global_scene = 0x4041,
    onoff_on_with_timed_off = 0x4042,           // [ u8: on_off_control, u16: on_time, u16: off_wait_time ]

    // Cluster 500: IAS Zone (server -> client)
    ias_zone_enroll_response = 0x4000,
    ias_zone_initiate_normal_operation = 0x4001,
    ias_zone_initiate_test_mode = 0x4002,

    // Cluster 500: IAS Zone (client -> server)
    ias_zone_status_change = 0x4000,
    ias_zone_enroll_request = 0x4001,

    // Cluster EF00: Tuya
    tuya_data_request = 0x4000,
    tuya_data_response = 0x4001,
    tuya_data_report = 0x4002,
    tuya_data_query = 0x4003,
    tuya_mcu_version_req = 0x4010,
    tuya_mcu_version_rsp = 0x4011,
    tuya_mcu_ota_notify = 0x4012,
    tuya_ota_block_data_req = 0x4013,
    tuya_ota_block_data_rsp = 0x4014,
    tuya_mcu_ota_result = 0x4015,
    tuya_mcu_sync_time = 0x4024,

    // Manufacturer-specific commands can be defined starting from 0x8000
}

enum ZCLClusterCommand : ubyte
{
    //...
    unknown = 0,

    // Manufacturer-specific commands can be defined starting from 0x80
}

enum ZCLStatus : ubyte
{
    success = 0x00,
    failure = 0x01,
    not_authorized = 0x7e,
    reserved_field_not_zero = 0x7f,
    malformed_command = 0x80,
    unsup_cluster_command = 0x81,
    unsup_general_command = 0x82,
    unsup_manuf_cluster_command = 0x83,
    unsup_manuf_general_command = 0x84,
    invalid_field = 0x85,
    unsupported_attribute = 0x86,
    invalid_value = 0x87,
    read_only = 0x88,
    insufficient_space = 0x89,
    duplicate_exists = 0x8a,
    not_found = 0x8b,
    unreportable_attribute = 0x8c,
    invalid_data_type = 0x8d,
    invalid_selector = 0x8e,
    write_only = 0x8f,
    inconsistent_startup_state = 0x90,
    defined_out_of_band = 0x91,
    inconsistent = 0x92,
    action_denied = 0x93,
    timeout = 0x94,
    abort = 0x95,
    invalid_image = 0x96,
    wait_for_data = 0x97,
    no_image_available = 0x98,
    require_more_image = 0x99,
    notification_pending = 0x9a,
    hardware_failure = 0xc0,
    software_failure = 0xc1,
    calibration_error = 0xc2,
    unsupported_cluster = 0xc3
}

ZCLHeader make_zcl_response_header(ZCLCommand command, ref const ZCLHeader req)
{
    ZCLHeader hdr;
    hdr.control = (req.control & ZCLControlFlags.response) | ZCLControlFlags.disable_default_response;
    hdr.control ^= ZCLControlFlags.response;
    if (command >= 0x8000)
    {
        hdr.control |= ZCLControlFlags.manufacturer_specific;
        assert(false, "TODO: lookup manufacturer code from table");
//      hdr.manufacturer_code = table[command - 0x8000];
    }
    else
        hdr.command = cast(ubyte)command;
    hdr.cluster_local = (command & 0x4000) != 0;
    hdr.seq = req.seq;
    return hdr;
}

enum ZCLDataType : ubyte
{
    no_data = 0x00,
    data8 = 0x08,
    data16 = 0x09,
    data24 = 0x0a,
    data32 = 0x0b,
    data40 = 0x0c,
    data48 = 0x0d,
    data56 = 0x0e,
    data64 = 0x0f,
    boolean = 0x10,
    bitmap8 = 0x18,
    bitmap16 = 0x19,
    bitmap24 = 0x1a,
    bitmap32 = 0x1b,
    bitmap40 = 0x1c,
    bitmap48 = 0x1d,
    bitmap56 = 0x1e,
    bitmap64 = 0x1f,
    uint8 = 0x20,
    uint16 = 0x21,
    uint24 = 0x22,
    uint32 = 0x23,
    uint40 = 0x24,
    uint48 = 0x25,
    uint56 = 0x26,
    uint64 = 0x27,
    int8 = 0x28,
    int16 = 0x29,
    int24 = 0x2a,
    int32 = 0x2b,
    int40 = 0x2c,
    int48 = 0x2d,
    int56 = 0x2e,
    int64 = 0x2f,
    enum8 = 0x30,
    enum16 = 0x31,
    semi_prec_float = 0x38,
    single_prec_float = 0x39,
    double_prec_float = 0x3a,
    octet_string = 0x41,
    char_string = 0x42,
    long_octet_string = 0x43,
    long_char_string = 0x44,
    array = 0x48,
    struct_ = 0x4c,
    set = 0x50,
    bag = 0x51,
    time_of_day = 0xe0,
    date = 0xe1,
    utc_time = 0xe2,
    cluster_id = 0xe8,
    attribute_id = 0xe9,
    bacnet_oui = 0xea,
    ieee_address = 0xf0,
    security_key = 0xf1,
    unknown = 0xff
}

enum ZCLAccess : ubyte
{
    unknown = 0,
    read = 1,
    write = 2,
    report = 4,

    read_write = read | write,
    read_report = read | report,
    write_report = write | report,
    read_write_report = read | write | report
}

enum ZCLPowerSource : ubyte
{
    unknown = 0,
    mains_single_phase = 1,
    mains_three_phase = 2,
    battery = 3,
    dc_source = 4,
    emergency_generator = 5,
    emergency_mains_transfer_switch = 6
}

struct ZCLHeader
{
    enum min_length = 3;

    ubyte control;
    ubyte seq;
    ubyte command;
    bool cluster_local;
    ushort manufacturer_code;
}

ptrdiff_t decode_zcl_header(const(void)[] data, out ZCLHeader hdr)
{
    if (data.length < 3)
        return -1;

    auto bytes = cast(const ubyte[])data;
    hdr.control = bytes[0];
    size_t offset = (hdr.control & ZCLControlFlags.manufacturer_specific) ? 2 : 0;
    if (offset)
    {
        if (data.length < 5)
            return -1;
        hdr.manufacturer_code = bytes[1..3].littleEndianToNative!ushort;
    }
    hdr.seq = bytes[1 + offset];
    hdr.command = cast(ZCLCommand)bytes[2 + offset];
    hdr.cluster_local = (hdr.control & ZCLControlFlags.frame_type_mask) == ZCLControlFlags.frame_type_cluster;
    return 3 + offset;
}

ptrdiff_t format_zcl_header(ref ZCLHeader hdr, void[] buffer)
{
    size_t offset = hdr.manufacturer_code != 0 ? 2 : 0;
    if (buffer.length < 3 + offset)
        return -1;

    auto bytes = cast(ubyte[])buffer;
    bytes[0] = hdr.control | (hdr.cluster_local ? ZCLControlFlags.frame_type_cluster : 0) | (hdr.manufacturer_code ? ZCLControlFlags.manufacturer_specific : 0);
    if (hdr.manufacturer_code)
        bytes[1..3] = hdr.manufacturer_code.nativeToLittleEndian;
    bytes[1 + offset] = hdr.seq;
    bytes[2 + offset] = hdr.command & 0xFF;
    return 3 + offset;
}

unittest
{
    ZCLHeader request;
    request.control = ZCLControlFlags.frame_type_cluster | ZCLControlFlags.response;
    request.cluster_local = true;
    request.seq = 42;

    ZCLHeader default_response = make_zcl_response_header(ZCLCommand.default_response, request);
    assert(!default_response.cluster_local);
    assert(default_response.command == ZCLCommand.default_response);
    assert(default_response.seq == request.seq);
    assert(!(default_response.control & ZCLControlFlags.response));
    assert(default_response.control & ZCLControlFlags.disable_default_response);

    ZCLHeader enroll_response = make_zcl_response_header(ZCLCommand.ias_zone_enroll_response, request);
    assert(enroll_response.cluster_local);
    assert(enroll_response.command == 0);
    assert(enroll_response.seq == request.seq);

    ubyte[3] bytes;
    assert(format_zcl_header(default_response, bytes[]) == bytes.length);
    assert((bytes[0] & ZCLControlFlags.frame_type_mask) == ZCLControlFlags.frame_type_global);
    assert(bytes[1] == request.seq);
    assert(bytes[2] == ZCLCommand.default_response);
}

// ZCL reserves one value of each integer type to mean "no reading"
bool is_non_value(ZCLDataType type, const(ubyte)[] wire) pure nothrow @nogc
{
    if (type < ZCLDataType.uint8 || type > ZCLDataType.int64)
        return false;
    bool signed = type >= ZCLDataType.int8;
    foreach (b; wire[0 .. $-1])
        if (b != (signed ? 0 : 0xFF))
            return false;
    return wire[$-1] == (signed ? 0x80 : 0xFF);
}

ptrdiff_t get_zcl_value(ZCLDataType type, const(ubyte)[] data, out Variant r) nothrow @nogc
{
    import urt.array;
    import urt.time;
    import router.iface.mac;

    switch (type) with (ZCLDataType)
    {
        case no_data:
            return 0;

        case boolean:
            if (data.length < 1)
                return -1;
            r = Variant(data[0] != 0);
            return 1;

        case bitmap8,
             uint8,
             int8,
             enum8:
            if (data.length < 1)
                return -1;
            if (type == ZCLDataType.int8)
                r = Variant(cast(int)cast(byte)data[0]);
            else
                r = Variant(cast(uint)data[0]);
            return 1;

        case bitmap16,
             uint16,
             int16,
             enum16:
            if (data.length < 2)
                return -1;
            ushort u16 = data[0..2].littleEndianToNative!ushort;
            if (type == ZCLDataType.int16)
                r = Variant(cast(int)cast(short)u16);
            else
                r = Variant(cast(uint)u16);
            return 2;

        case bitmap24,
             uint24,
             int24:
            if (data.length < 3)
                return -1;
            ushort u24 = data[0..2].littleEndianToNative!ushort;
            if (type == ZCLDataType.int24)
                r = Variant(u24 | (int(data[2] << 24) >> 8));
            else
                r = Variant(uint(u24 | (data[2] << 16)));
            return 3;

        case bitmap32,
             uint32,
             int32: 
            if (data.length < 4)
                return -1;
            uint u32 = data[0..4].littleEndianToNative!uint;
            if (type == ZCLDataType.int32)
                r = Variant(cast(int)u32);
            else
                r = Variant(u32);
            return 4;

        case bitmap40,
             uint40,
             int40:
            if (data.length < 5)
                return -1;
            ulong u40 = data[0..4].littleEndianToNative!uint;
            if (type == ZCLDataType.int40)
                r = Variant(long(u40 | (long(data[4]) << 56 >> 24)));
            else
                r = Variant(u40 | (ulong(data[4]) << 32));
            return 5;

        case bitmap48,
             uint48,
             int48:
            if (data.length < 6)
                return -1;
            ulong u48 = data[0..4].littleEndianToNative!uint | (ulong(data[4..6].littleEndianToNative!ushort) << 32);
            long high_bits = data[4..6].littleEndianToNative!ushort;
            if (type == ZCLDataType.int48)
                r = Variant(long(u48 | (high_bits << 48 >> 16)));
            else
                r = Variant(u48 | (high_bits << 32));
            return 6;

        case bitmap56,
             uint56,
             int56:
            if (data.length < 7)
                return -1;
            ulong u56 = data[0..4].littleEndianToNative!uint | (ulong(data[4..6].littleEndianToNative!ushort) << 32);
            if (type == ZCLDataType.int56)
                r = Variant(long(u56 | (long(data[6]) << 56 >> 8)));
            else
                r = Variant(u56 | (ulong(data[6]) << 48));
            return 7;

        case bitmap64,
             uint64,
             int64:
            if (data.length < 8)
                return -1;
            ulong u64 = data[0..8].littleEndianToNative!ulong;
            if (type == ZCLDataType.int64)
                r = Variant(cast(long)u64);
            else
                r = Variant(u64);
            return 8;

        case semi_prec_float:
            if (data.length < 2)
                return -1;
            return -1;

        case single_prec_float:
            if (data.length < 4)
                return -1;
            r = Variant(data[0..4].littleEndianToNative!float);
            return 4;

        case double_prec_float:
            if (data.length < 8)
                return -1;
            r = Variant(data[0..8].littleEndianToNative!double);
            return 8;

        case char_string:
            if (data.length < 1 || data.length < 1 + data[0])
                return -1;
            r = Variant(cast(const(char)[])data[1 .. 1 + data[0]]);
            return 1 + data[0];

        case long_char_string:
            if (data.length < 2)
                return -1;
            size_t len = data[0..2].littleEndianToNative!ushort;
            if (data.length < 2 + len)
                return -1;
            r = Variant(cast(const(char)[])data[2 .. 2 + len]);
            return 2 + len;

        case data8:
             ..
        case data64:
            size_t len = (type & 7) + 1;
            if (data.length < len)
                return -1;
            r = Variant(cast(const(void)[])data[0 .. len]);
            return len;

        case security_key:
            if (data.length < 16)
                return -1;
            r = Variant(cast(const(void)[])data[0 .. 16]);
            return 16;

        case octet_string:
            if (data.length < 1 || data.length < 1 + data[0])
                return -1;
            r = Variant(cast(const(void)[])data[1 .. 1 + data[0]]);
            return 1 + data[0];

        case long_octet_string:
            if (data.length < 2)
                return -1;
            size_t len = data[0..2].littleEndianToNative!ushort;
            if (data.length < 2 + len)
                return -1;
            r = Variant(cast(const(void)[])data[2 .. 2 + len]);
            return 2 + len;

        case time_of_day:
            if (data.length < 4)
                return -1;
            r = Variant(data[0..4].littleEndianToNative!uint.dur!"seconds");
            return 4;

        case date:
            if (data.length < 4)
                return -1;
            uint val = data[0..4].littleEndianToNative!uint;
            DateTime dt;
            dt.day = val & 0x1f;
            dt.month = cast(Month)((val >> 5) & 0x0f);
            dt.year = (val >> 9) & 0x7f;
            r = Variant(dt.getSysTime());
            return 4;

        case utc_time:
            if (data.length < 4)
                return -1;
            uint val = data[0..4].littleEndianToNative!uint; // seconds since 2000-01-01
            ulong unix_time = (cast(ulong)val + 946684800) * 1_000_000_000; // to nanoseconds since 1970-01-01
            r = Variant(unix_time.from_unix_time_ns());
            return 4;

        case ieee_address:
            if (data.length < 8)
                return -1;
            EUI64 eui;
            eui.ul = data[0..8].bigEndianToNative!ulong;
            r = Variant(eui);
            return 8;

        case array, set, bag:
            if (data.length < 2)
                return -1;

            ZCLDataType element_type = cast(ZCLDataType)data[0];
            size_t count = data[1];
            size_t len = 2;

            ref Array!Variant arr = r.asArray();
            arr.reserve(count);

            foreach (i; 0 .. count)
            {
                ref Variant t = arr.pushBack();
                ptrdiff_t taken = get_zcl_value(element_type, data[len .. $], t);
                if (taken < 0)
                {
                    r = null;
                    return -1;
                }
                len += taken;
            }
            return len;

        case struct_:
            if (data.length < 1)
                return -1;

            size_t count = data[0];
            size_t len = 1;

            ref Array!Variant arr = r.asArray();
            arr.reserve(count);

            foreach (i; 0 .. count)
            {
                if (data.length < len + 1)
                    return -1;
                ZCLDataType element_type = cast(ZCLDataType)data[len++];

                ref Variant t = arr.pushBack();
                ptrdiff_t taken = get_zcl_value(element_type, data[len .. $], t);
                if (taken < 0)
                {
                    r = null;
                    return -1;
                }
                len += taken;
            }
            return len;

        default:
            return -1;
    }
}

ptrdiff_t set_zcl_value(ZCLDataType type, Variant value, ubyte[] buffer) nothrow @nogc
{
    import urt.result;
    import manager.value;

    switch (type) with (ZCLDataType)
    {
        case no_data:
            return 0;

        case boolean:
            if (buffer.length < 1)
                return -1;
            bool b;
            if (auto r = value.from_variant(b))
                return -1;
            buffer[0] = b ? 1 : 0;
            return 1;

        case bitmap8,
             uint8,
             int8,
             enum8:
            if (buffer.length < 1)
                return -1;
            buffer[0] = cast(ubyte)value.as!uint;
            return 1;

        case bitmap16,
             uint16,
             int16,
             enum16:
            if (buffer.length < 2)
                return -1;
            buffer[0..2] = (cast(ushort)value.as!uint).nativeToLittleEndian;
            return 2;

        case bitmap24,
             uint24,
             int24:
            if (buffer.length < 3)
                return -1;
            uint v = value.as!uint;
            buffer[0..2] = (cast(ushort)v).nativeToLittleEndian;
            buffer[2] = cast(ubyte)(v >> 16);
            return 3;

        case bitmap32,
             uint32,
             int32:
            if (buffer.length < 4)
                return -1;
            buffer[0..4] = value.as!uint.nativeToLittleEndian;
            return 4;

        case bitmap40,
             uint40,
             int40:
            if (buffer.length < 5)
                return -1;
            ulong v = value.as!ulong;
            buffer[0..4] = (cast(uint)v).nativeToLittleEndian;
            buffer[4] = cast(ubyte)(v >> 32);
            return 5;

        case bitmap48,
             uint48,
             int48:
            if (buffer.length < 6)
                return -1;
            ulong v = value.as!ulong;
            buffer[0..4] = (cast(uint)v).nativeToLittleEndian;
            buffer[4..6] = (cast(ushort)(v >> 32)).nativeToLittleEndian;
            return 6;

        case bitmap56,
             uint56,
             int56:
            if (buffer.length < 7)
                return -1;
            ulong v = value.as!ulong;
            buffer[0..4] = (cast(uint)v).nativeToLittleEndian;
            buffer[4..6] = (cast(ushort)(v >> 32)).nativeToLittleEndian;
            buffer[6] = cast(ubyte)(v >> 48);
            return 7;

        case bitmap64,
             uint64,
             int64:
            if (buffer.length < 8)
                return -1;
            buffer[0..8] = value.as!ulong.nativeToLittleEndian;
            return 8;

        case single_prec_float:
            if (buffer.length < 4)
                return -1;
            float f = value.asFloat;
            buffer[0..4] = (*cast(uint*)&f).nativeToLittleEndian;
            return 4;

        case double_prec_float:
            if (buffer.length < 8)
                return -1;
            double d = value.asDouble;
            buffer[0..8] = (*cast(ulong*)&d).nativeToLittleEndian;
            return 8;

        case char_string:
            if (!value.isString)
                return -1;
            const(char)[] s = value.asString;
            if (s.length > 0xFE || buffer.length < 1 + s.length)
                return -1;
            buffer[0] = cast(ubyte)s.length;
            buffer[1 .. 1 + s.length] = cast(const(ubyte)[])s;
            return cast(ptrdiff_t)(1 + s.length);

        case long_char_string:
            if (!value.isString)
                return -1;
            const(char)[] s = value.asString;
            if (buffer.length < 2 + s.length)
                return -1;
            buffer[0..2] = (cast(ushort)s.length).nativeToLittleEndian;
            buffer[2 .. 2 + s.length] = cast(const(ubyte)[])s;
            return cast(ptrdiff_t)(2 + s.length);

        case octet_string:
            if (!value.isString)
                return -1;
            const(void)[] s = value.asBuffer;
            if (s.length > 0xFE || buffer.length < 1 + s.length)
                return -1;
            buffer[0] = cast(ubyte)s.length;
            buffer[1 .. 1 + s.length] = cast(const(ubyte)[])s;
            return cast(ptrdiff_t)(1 + s.length);

        case long_octet_string:
            if (!value.isString)
                return -1;
            const(void)[] s = value.asBuffer;
            if (buffer.length < 2 + s.length)
                return -1;
            buffer[0..2] = (cast(ushort)s.length).nativeToLittleEndian;
            buffer[2 .. 2 + s.length] = cast(const(ubyte)[])s;
            return cast(ptrdiff_t)(2 + s.length);

        default:
            return -1;
    }
}

unittest
{
    static immutable ubyte[] ones = [0xFF, 0xFF, 0xFF, 0xFF];
    static immutable ubyte[] near = [0xFE, 0xFF, 0xFF, 0xFF];
    static immutable ubyte[] zero = [0, 0, 0, 0];
    static immutable ubyte[] lowest = [0, 0, 0, 0x80];
    static immutable ubyte[] above_lowest = [1, 0, 0, 0x80];
    foreach (n; 1 .. 5)
    {
        auto u = cast(ZCLDataType)(ZCLDataType.uint8 + n - 1);
        auto s = cast(ZCLDataType)(ZCLDataType.int8 + n - 1);
        auto bits = cast(ZCLDataType)(ZCLDataType.bitmap8 + n - 1);
        assert(is_non_value(u, ones[0 .. n]) && is_non_value(s, lowest[$-n .. $]));
        assert(!is_non_value(u, near[0 .. n]) && !is_non_value(u, zero[0 .. n]) && !is_non_value(u, lowest[$-n .. $]));
        assert(!is_non_value(s, ones[0 .. n]) && !is_non_value(s, zero[0 .. n]));
        assert(!is_non_value(bits, ones[0 .. n]));
    }
    assert(!is_non_value(ZCLDataType.int32, above_lowest));
    assert(!is_non_value(ZCLDataType.enum8, ones[0 .. 1]) && !is_non_value(ZCLDataType.boolean, ones[0 .. 1]));
}
