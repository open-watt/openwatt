module tools.protobuf;

import urt.array;
import urt.conv;
import urt.string;
import urt.traits;


mixin template LoadProtobuf(string name)
{
    static foreach (i; 0 .. spec.enums.length)
        mixin(generate_enum(spec.enums[i]));

    static foreach (i; 0 .. spec.messages.length)
        mixin(generate_message(spec.messages[i], spec.syntax));

private:
    import tools.protobuf.parse;
    import urt.array;
    import urt.string;

    enum text = import(name);
    enum ProtoSpec spec = parse_proto(text, null);
}


enum WireType : ubyte
{
    varint = 0,
    fixed64 = 1,
    length_delimited = 2,
    fixed32 = 5,
    zigzag = 8
}

struct FieldInfo
{
    uint id;
    ubyte wire;
    ushort ty;
    ubyte oneof; // members of the same oneof share a number, 0 is none
}

enum uint max_field_id = 536_870_911;

struct ProtoOptional(T)
{
    bool present;
    T value;

    ref T ensure() return
    {
        present = true;
        return value;
    }

    static if (!is(T == struct))
    {
        void set(T value)
        {
            present = true;
            this.value = value;
        }
    }

    void clear()
    {
        present = false;
        value = T.init;
    }
}

// walks one message; bytes borrows from the buffer
struct ProtoReader
{
pure nothrow @nogc:

    const(ubyte)[] buffer;
    uint id;
    WireType wire;
    bool failed;
    ulong value;
    const(ubyte)[] bytes;

    this(const(ubyte)[] buffer)
    {
        this.buffer = buffer;
    }

    bool next()
    {
        import urt.endian : littleEndianToNative;

        if (failed || !buffer.length)
            return false;

        failed = true;
        ulong tag;
        ptrdiff_t taken = get_varint(buffer, tag);
        ulong field_id = tag >> 3;
        if (taken <= 0 || field_id == 0 || field_id > max_field_id)
            return false;
        buffer = buffer[taken .. $];
        id = cast(uint)field_id;
        wire = cast(WireType)(tag & 7);

        switch (wire)
        {
            case WireType.varint:
                taken = get_varint(buffer, value);
                break;
            case WireType.length_delimited:
                taken = get_length_delimited(buffer, bytes);
                break;
            case WireType.fixed32:
                if (buffer.length < 4)
                    return false;
                value = buffer[0 .. 4].littleEndianToNative!uint;
                taken = 4;
                break;
            case WireType.fixed64:
                if (buffer.length < 8)
                    return false;
                value = buffer[0 .. 8].littleEndianToNative!ulong;
                taken = 8;
                break;
            default:
                return false;
        }
        if (taken <= 0)
            return false;
        buffer = buffer[taken .. $];
        failed = false;
        return true;
    }
}

// Fills its buffer from the end: write fields last to first, then close a message once its length is known.
struct ProtoWriter
{
pure nothrow @nogc:

    this(ubyte[] buffer)
    {
        _buffer = buffer;
        _start = buffer.length;
    }

    const(ubyte)[] data() const
        => _buffer[_start .. $];

    size_t length() const
        => _buffer.length - _start;

    void raw(const(ubyte)[] value)
    {
        assert(value.length <= _start, "message too long");
        size_t end = _start;
        _start -= value.length;
        _buffer[_start .. end] = value[];
    }

    void varint(uint id, ulong value)
    {
        put(value);
        put(ulong(id) << 3 | WireType.varint);
    }

    void fixed32(uint id, uint value)
    {
        import urt.endian : nativeToLittleEndian;
        ubyte[4] wire = value.nativeToLittleEndian;
        raw(wire[]);
        put(ulong(id) << 3 | WireType.fixed32);
    }

    void bytes(uint id, const(ubyte)[] value)
    {
        size_t mark = length;
        raw(value);
        close(id, mark);
    }

    // mark is the length before the message's own fields were written
    void close(uint id, size_t mark)
    {
        put(length - mark);
        put(ulong(id) << 3 | WireType.length_delimited);
    }

private:
    ubyte[] _buffer;
    size_t _start;

    void put(ulong value)
    {
        ubyte[10] wire = void;
        size_t taken = put_varint(wire[], value);
        raw(wire[0 .. taken]);
    }
}

size_t buffer_len(T)(ref const T msg) pure nothrow @nogc
{
    static assert(is(typeof(T.syntax)), "T must be a protobuf message struct");
    enum pack = T.syntax == 3;

    size_t len = 0;
    static foreach (i; 0 .. msg.tupleof.length)
    {{
        enum info = __traits(getAttributes, msg.tupleof[i])[0];
        alias Field = typeof(msg.tupleof[i]);
        enum tag = (ulong(info.id) << 3) | (info.wire & 7);
        static if (is(Field == ProtoOptional!U, U))
        {
            if (msg.tupleof[i].present)
                len += varint_len(tag) + encode_len!(pack, info.wire)(msg.tupleof[i].value);
        }
        else
            len += varint_len(tag) + encode_len!(pack, info.wire)(msg.tupleof[i]);
    }}
    return len;
}

size_t proto_serialise(T)(ubyte[] buffer, ref const T msg) pure nothrow @nogc
{
    static assert(is(typeof(msg.syntax)), "T must be a protobuf message struct");
    enum pack = T.syntax == 3;

    size_t offset = 0;
    static foreach (i; 0 .. msg.tupleof.length)
    {{
        enum info = __traits(getAttributes, msg.tupleof[i])[0];
        ulong tag = (ulong(info.id) << 3) | (info.wire & 7);
        alias Field = typeof(msg.tupleof[i]);
        static if (is(Field == ProtoOptional!U, U))
        {
            if (msg.tupleof[i].present)
            {
                offset += put_varint(buffer[offset .. $], tag);
                offset += buffer[offset .. $].encode_value!(pack, info.wire)(msg.tupleof[i].value);
            }
        }
        else
        {
            offset += put_varint(buffer[offset .. $], tag);
            offset += buffer[offset .. $].encode_value!(pack, info.wire)(msg.tupleof[i]);
        }
    }}
    return offset;
}

pragma(inline, true)
ptrdiff_t proto_deserialise(T)(const(ubyte)[] buffer, out T msg) nothrow @nogc
    => proto_merge(buffer, msg);

// adds to what the message already holds, as for a singular message that arrives in several parts
ptrdiff_t proto_merge(T)(const(ubyte)[] buffer, ref T msg) nothrow @nogc
{
    static assert(is(typeof(msg.syntax)), "T must be a protobuf message struct");
    enum pack = T.syntax == 3;

    size_t offset = 0;
    while (offset < buffer.length)
    {
        ulong tag;
        ptrdiff_t tag_len = buffer[offset .. $].get_varint(tag);
        if (tag_len <= 0)
            return -1;
        offset += tag_len;
        ulong field_id = tag >> 3;
        if (field_id == 0 || field_id > max_field_id)
            return -1;
        member: switch (cast(uint)field_id)
        {
            static foreach (i; 0 .. msg.tupleof.length)
            {{
                enum info = __traits(getAttributes, msg.tupleof[i])[0];
                case info.id:
                    if ((info.wire & 7) != (tag & 7))
                        goto default; // wire type mismatch, skip this field
                    alias Field = typeof(msg.tupleof[i]);
                    static if (is(Field == ProtoOptional!U, U))
                    {
                        static if (info.oneof)
                            static foreach (j; 0 .. msg.tupleof.length)
                                static if (j != i && __traits(getAttributes, msg.tupleof[j])[0].oneof == info.oneof)
                                    msg.tupleof[j].clear();
                        msg.tupleof[i].present = true;
                        static if (is(typeof(U.syntax)))
                        {
                            const(ubyte)[] block;
                            ptrdiff_t taken = get_length_delimited(buffer[offset .. $], block);
                            if (taken <= 0 || proto_merge(block, msg.tupleof[i].value) < 0)
                                return -1;
                        }
                        else
                            ptrdiff_t taken = decode_value!(pack, info.wire)(buffer[offset..$], msg.tupleof[i].value);
                    }
                    else
                        ptrdiff_t taken = decode_value!(pack, info.wire)(buffer[offset..$], msg.tupleof[i]);
                    if (taken < 0)
                        return -1;
                    offset += taken;
                    break member;
            }}
            default:
                ptrdiff_t taken = skip_wire_value(buffer[offset .. $], cast(WireType)(tag & 7));
                if (taken <= 0)
                    return -1;
                offset += taken;
                break;
        }
    }
    return offset;
}

size_t encode_len(bool pack, ubyte ty, T)(auto ref const T value) pure nothrow @nogc
{
    static if (is(T == Array!ubyte))
    {
        size_t len = value.length;
        return varint_len(len) + len;
    }
    else static if (is(T == Array!U, U))
    {
        static if (pack)
        {
            assert(false);
        }
        else
        {
            assert(false);
        }
    }
    else static if (is_boolean!T)
        return 1;
    else static if (is_some_int!T || is_enum!T)
    {
        static if (is_enum!T)
            alias I = EnumType!T;
        else
            alias I = T;
        static if (is(I == uint))
        {
            static if (ty == WireType.fixed32)
                return 4;
            else
                return varint_len(value);
        }
        else static if (is(I == int))
        {
            static if (ty == WireType.zigzag)
                return varint_len((value << 1) ^ (value >> 31));
            else static if (ty == WireType.fixed32)
                return 4;
            else
                return varint_len(value);
        }
        else static if (is(I == ulong))
        {
            static if (ty == WireType.fixed64)
                return 8;
            else
                return varint_len(value);
        }
        else static if (is(I == long))
        {
            static if (ty == WireType.zigzag)
                return varint_len((value << 1) ^ (value >> 63));
            else static if (ty == WireType.fixed64)
                return 8;
            else
                return varint_len(value);
        }
        else
            static assert(false, "Unsupported integer type");
    }
    else static if (is(T == float))
        return 4;
    else static if (is(T == double))
        return 8;
    else static if (is(T == String))
    {
        size_t len = value.length;
        return varint_len(len) + len;
    }
    else static if (is(T == struct))
    {
        size_t len = buffer_len(value);
        return varint_len(len) + len;
    }
    else
        static assert(false, "Unsupported type");
}

size_t encode_value(bool pack, ubyte ty, T)(ubyte[] buffer, auto ref const T value) pure nothrow @nogc
{
    import urt.endian;
    static if (is(T == Array!ubyte))
    {
        size_t len = value.length;
        size_t offset = buffer.put_varint(len);
        buffer[offset .. offset + len] = value[];
        return offset + len;
    }
    else static if (is(T == Array!U, U))
    {
        static if (pack)
        {
            assert(false);
        }
        else
        {
            assert(false);
        }
    }
    else static if (is_boolean!T)
    {
        buffer[0] = value ? 1 : 0;
        return 1;
    }
    else static if (is_some_int!T || is_enum!T)
    {
        static if (is_enum!T)
            alias I = EnumType!T;
        else
            alias I = T;
        static if (is(I == uint))
        {
            static if (ty == WireType.fixed32)
            {
                buffer[0..4] = value.nativeToLittleEndian;
                return 4;
            }
            else
                return put_varint(buffer, value);
        }
        else static if (is(I == int))
        {
            static if (ty == WireType.zigzag)
                return put_varint(buffer, (value << 1) ^ (value >> 31));
            else static if (ty == WireType.fixed32)
            {
                buffer[0..4] = value.nativeToLittleEndian;
                return 4;
            }
            else
                return put_varint(buffer, value);
        }
        else static if (is(I == ulong))
        {
            static if (ty == WireType.fixed64)
            {
                buffer[0..8] = value.nativeToLittleEndian;
                return 8;
            }
            else
                return put_varint(buffer, value);
        }
        else static if (is(I == long))
        {
            static if (ty == WireType.zigzag)
                return put_varint(buffer, (value << 1) ^ (value >> 63));
            else static if (ty == WireType.fixed64)
            {
                buffer[0..8] = value.nativeToLittleEndian;
                return 8;
            }
            else
                return put_varint(buffer, value);
        }
        else
            static assert(false, "Unsupported integer type");
    }
    else static if (is(T == float))
    {
        buffer[0..4] = value.nativeToLittleEndian;
        return 4;
    }
    else static if (is(T == double))
    {
        buffer[0..8] = value.nativeToLittleEndian;
        return 8;
    }
    else static if (is(T == String))
    {
        size_t len = value.length;
        size_t offset = buffer.put_varint(len);
        buffer[offset .. offset + len] = cast(ubyte[])value[];
        return offset + len;
    }
    else static if (is(T == struct))
    {
        size_t len = buffer_len(value);
        size_t offset = buffer.put_varint(len);
        size_t written = proto_serialise(buffer[offset .. $], value);
        debug assert(written == len);
        return offset + written;
    }
    else
        static assert(false, "Unsupported type");
}

ptrdiff_t decode_value(bool pack, ubyte ty, T)(const(ubyte)[] buffer, ref T value) nothrow @nogc
{
    import urt.endian;
    static if (ty == WireType.fixed32 || ty == WireType.fixed64)
        if (buffer.length < (ty == WireType.fixed32 ? 4 : 8))
            return -1;

    static if ((ty & 7) == WireType.varint)
    {
        ulong val;
        ptrdiff_t offset = get_varint(buffer, val);
        if (offset <= 0)
            return -1;
    }
    else static if (ty == WireType.length_delimited)
    {
        const(ubyte)[] block;
        ptrdiff_t offset = get_length_delimited(buffer, block);
        if (offset <= 0)
            return -1;
    }
    else static if (is(T == float))
    {
        value = buffer[0..4].littleEndianToNative!float;
        size_t offset = 4;
    }
    else static if (is(T == double))
    {
        value = buffer[0..8].littleEndianToNative!double;
        size_t offset = 8;
    }
    else static if (ty == WireType.fixed32)
    {
        uint val = buffer[0..4].littleEndianToNative!uint;
        size_t offset = 4;
    }
    else static if (ty == WireType.fixed64)
    {
        ulong val = buffer[0..8].littleEndianToNative!ulong;
        size_t offset = 8;
    }

    static if (is(T == Array!ubyte))
    {
        value.clear();
        value.extend(block.length)[] = block[];
    }
    else static if (is(T == Array!U, U))
    {
        static if (pack)
        {
            assert(false);
        }
        else
        {
            assert(false);
        }
    }
    else static if (is_boolean!T)
        value = val != 0;
    else static if (is_some_int!T || is_enum!T)
    {
        static if (is_enum!T)
            alias I = EnumType!T;
        else
            alias I = T;
        static if (is(I == uint))
            value = cast(T)val;
        else static if (is(I == int))
        {
            static if (ty == WireType.zigzag)
                value = cast(T)(cast(int)(val >> 1) ^ -int(val & 1));
            else
                value = cast(T)cast(long)val;
        }
        else static if (is(I == ulong))
            value = cast(T)val;
        else static if (is(I == long))
        {
            static if (ty == WireType.zigzag)
                value = cast(T)(long(val >> 1) ^ -long(val & 1));
            else
                value = cast(T)cast(long)val;
        }
        else
            static assert(false, "Unsupported integer type");
    }
    else static if (is(T == String))
    {
        import urt.mem;
        value = (cast(char[])block).make_string();
    }
    else static if (is(T == struct))
    {
        if (block.proto_deserialise(value) != block.length)
            return -1;
    }
    else static if (!is(T == float) && !is(T == double))
        static assert(false, "Unsupported type: " ~ T.stringof);
    return offset;
}

size_t varint_len(ulong value) pure nothrow @nogc
{
    size_t len = 1;
    while (value >>= 7)
        ++len;
    return len;
}

size_t put_varint(ubyte[] buffer, ulong value) pure nothrow @nogc
{
    size_t len = 0;
    while (true)
    {
        if (value < 0x80)
        {
            buffer[len++] = cast(ubyte)value;
            break;
        }
        buffer[len++] = 0x80 | (value & 0x7F);
        value >>= 7;
    }
    return len;
}

// Bytes consumed, 0 for incomplete input, or -1 for an overflowing value.
pragma(inline, false)
ptrdiff_t get_varint(const(ubyte)[] buffer, out ulong value, uint bits = 64) pure nothrow @nogc
{
    debug assert(bits == 32 || bits == 64);
    value = 0;
    uint shift;
    foreach (offset, b; buffer)
    {
        uint remaining = bits - shift;
        if (remaining <= 7 && b >= (1u << remaining))
            return -1;
        value |= ulong(b & 0x7F) << shift;
        if (b < 0x80)
            return offset + 1;
        shift += 7;
    }
    return 0;
}

pragma(inline, false)
private ptrdiff_t get_length_delimited(const(ubyte)[] buffer, out const(ubyte)[] block) pure nothrow @nogc
{
    ulong length;
    ptrdiff_t prefix = get_varint(buffer, length);
    if (prefix <= 0 || length > buffer.length - cast(size_t)prefix)
        return -1;
    size_t end = cast(size_t)prefix + cast(size_t)length;
    block = buffer[prefix .. end];
    return end;
}

pragma(inline, false)
private ptrdiff_t skip_wire_value(const(ubyte)[] buffer, WireType wire) pure nothrow @nogc
{
    switch (wire)
    {
        case WireType.varint:
            ulong ignored;
            return get_varint(buffer, ignored);
        case WireType.fixed64:
            return buffer.length >= 8 ? 8 : -1;
        case WireType.length_delimited:
            const(ubyte)[] block;
            return get_length_delimited(buffer, block);
        case WireType.fixed32:
            return buffer.length >= 4 ? 4 : -1;
        default:
            return -1;
    }
}

version (unittest)
{
    private struct LargeTagMessage
    {
        enum syntax = 3;
        @FieldInfo(16, WireType.varint, 0) uint value;
    }

    private struct MaxTagMessage
    {
        enum syntax = 3;
        @FieldInfo(max_field_id, WireType.varint, 0) uint value;
    }

    private struct OptionalIntMessage
    {
        enum syntax = 3;
        @FieldInfo(2, WireType.varint, 0) ProtoOptional!int value;
    }

    private struct OptionalBytesMessage
    {
        enum syntax = 3;
        @FieldInfo(3, WireType.length_delimited, 0) ProtoOptional!(Array!ubyte) value;
    }

    private struct NestedMessage
    {
        enum syntax = 3;
        this(this) @disable;
        @FieldInfo(1, WireType.varint, 0) uint value;
    }

    private struct OptionalMessage
    {
        enum syntax = 3;
        @FieldInfo(4, WireType.length_delimited, 0) ProtoOptional!NestedMessage value;
    }

    private struct MergeMessage
    {
        enum syntax = 3;
        @FieldInfo(1, WireType.length_delimited, 0) ProtoOptional!OptionalIntMessage nested;
        @FieldInfo(2, WireType.varint, 0) ProtoOptional!int plain;
        @FieldInfo(3, WireType.varint, 0, 1) ProtoOptional!int first;
        @FieldInfo(4, WireType.varint, 0, 1) ProtoOptional!int second;
    }

    private struct BytesMessage
    {
        enum syntax = 3;
        @FieldInfo(1, WireType.length_delimited, 0) Array!ubyte value;
    }

    private struct Int64Message
    {
        enum syntax = 3;
        @FieldInfo(1, WireType.varint, 0) long value;
    }

    private struct SFixed64Message
    {
        enum syntax = 3;
        @FieldInfo(1, WireType.fixed64, 0) long value;
    }
}

unittest
{
    ubyte[3] truncated_nested_wire = [0x22, 0x01, 0x08];
    OptionalMessage invalid_nested;
    assert(proto_deserialise(truncated_nested_wire[], invalid_nested) == -1);
    LargeTagMessage large_tag;
    large_tag.value = 150;
    ubyte[4] large_tag_wire;
    assert(buffer_len(large_tag) == large_tag_wire.length);
    assert(proto_serialise(large_tag_wire[], large_tag) == large_tag_wire.length);
    ubyte[4] expected_large_tag_wire = [0x80, 0x01, 0x96, 0x01];
    assert(large_tag_wire == expected_large_tag_wire);

    MaxTagMessage max_tag;
    max_tag.value = 1;
    ubyte[6] max_tag_wire;
    assert(buffer_len(max_tag) == max_tag_wire.length);
    assert(proto_serialise(max_tag_wire[], max_tag) == max_tag_wire.length);
    ubyte[6] expected_max_tag_wire = [0xF8, 0xFF, 0xFF, 0xFF, 0x0F, 0x01];
    assert(max_tag_wire == expected_max_tag_wire);

    ubyte[2] zero_tag_wire = [0x00, 0x01];
    LargeTagMessage invalid_tag;
    assert(proto_deserialise(zero_tag_wire[], invalid_tag) == -1);
    ubyte[6] oversized_tag_wire = [0x80, 0x80, 0x80, 0x80, 0x10, 0x01];
    assert(proto_deserialise(oversized_tag_wire[], invalid_tag) == -1);

    OptionalIntMessage optional;
    ubyte[2] optional_wire;
    assert(buffer_len(optional) == 0);
    assert(proto_serialise(optional_wire[], optional) == 0);
    optional.value.set(0);
    assert(buffer_len(optional) == optional_wire.length);
    assert(proto_serialise(optional_wire[], optional) == optional_wire.length);
    ubyte[2] expected_optional_wire = [0x10, 0x00];
    assert(optional_wire == expected_optional_wire);

    OptionalIntMessage decoded_optional;
    assert(proto_deserialise(optional_wire[], decoded_optional) == optional_wire.length);
    assert(decoded_optional.value.present);
    assert(decoded_optional.value.value == 0);
    decoded_optional.value.clear();
    assert(!decoded_optional.value.present);
    assert(decoded_optional.value.value == 0);

    OptionalBytesMessage optional_bytes;
    ubyte[2] optional_bytes_value = [0xAA, 0xBB];
    optional_bytes.value.ensure().extend(2)[] = optional_bytes_value[];
    ubyte[4] optional_bytes_wire;
    assert(buffer_len(optional_bytes) == optional_bytes_wire.length);
    assert(proto_serialise(optional_bytes_wire[], optional_bytes) == optional_bytes_wire.length);
    ubyte[4] expected_optional_bytes_wire = [0x1A, 0x02, 0xAA, 0xBB];
    assert(optional_bytes_wire == expected_optional_bytes_wire);
    OptionalBytesMessage decoded_optional_bytes;
    assert(proto_deserialise(optional_bytes_wire[], decoded_optional_bytes) == optional_bytes_wire.length);
    assert(decoded_optional_bytes.value.present);
    assert(decoded_optional_bytes.value.value[] == optional_bytes_value[]);

    OptionalMessage optional_message;
    optional_message.value.ensure().value = 7;
    ubyte[4] optional_message_wire;
    assert(buffer_len(optional_message) == optional_message_wire.length);
    assert(proto_serialise(optional_message_wire[], optional_message) == optional_message_wire.length);
    ubyte[4] expected_optional_message_wire = [0x22, 0x02, 0x08, 0x07];
    assert(optional_message_wire == expected_optional_message_wire);
    OptionalMessage decoded_optional_message;
    assert(proto_deserialise(optional_message_wire[], decoded_optional_message) == optional_message_wire.length);
    assert(decoded_optional_message.value.present);
    assert(decoded_optional_message.value.value.value == 7);
    decoded_optional_message.value.clear();
    assert(!decoded_optional_message.value.present);
    assert(decoded_optional_message.value.value.value == 0);

    ubyte[8] bytes_wire = [0x0A, 0x03, 0x01, 0x02, 0x03, 0x0A, 0x01, 0x09];
    BytesMessage decoded_bytes;
    assert(proto_deserialise(bytes_wire[], decoded_bytes) == bytes_wire.length);
    ubyte[1] expected_bytes = [0x09];
    assert(decoded_bytes.value[] == expected_bytes[]);

    Int64Message int64_message;
    int64_message.value = -2;
    ubyte[11] int64_wire;
    assert(buffer_len(int64_message) == int64_wire.length);
    assert(proto_serialise(int64_wire[], int64_message) == int64_wire.length);
    ubyte[11] expected_int64_wire = [
        0x08, 0xFE, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xFF, 0xFF, 0xFF, 0x01
    ];
    assert(int64_wire == expected_int64_wire);
    Int64Message decoded_int64;
    assert(proto_deserialise(int64_wire[], decoded_int64) == int64_wire.length);
    assert(decoded_int64.value == -2);

    SFixed64Message sfixed64_message;
    sfixed64_message.value = -2;
    ubyte[9] sfixed64_wire;
    assert(buffer_len(sfixed64_message) == sfixed64_wire.length);
    assert(proto_serialise(sfixed64_wire[], sfixed64_message) == sfixed64_wire.length);
    ubyte[9] expected_sfixed64_wire = [
        0x09, 0xFE, 0xFF, 0xFF, 0xFF,
        0xFF, 0xFF, 0xFF, 0xFF
    ];
    assert(sfixed64_wire == expected_sfixed64_wire);
    SFixed64Message decoded_sfixed64;
    assert(proto_deserialise(sfixed64_wire[], decoded_sfixed64) == sfixed64_wire.length);
    assert(decoded_sfixed64.value == -2);
}

unittest
{
    static immutable ubyte[8] part = [0x0A, 2, 0x10, 5, 0x10, 7, 0x18, 1];
    static immutable ubyte[4] rest = [0x0A, 0, 0x20, 2];
    MergeMessage message;
    assert(proto_merge(part[], message) == part.length);
    assert(message.first.present && !message.second.present);
    assert(proto_merge(rest[], message) == rest.length);
    assert(message.nested.value.value.value == 5 && message.plain.value == 7);
    assert(!message.first.present && message.second.value == 2);
    assert(proto_deserialise(rest[], message) == rest.length);
    assert(message.nested.present && !message.nested.value.value.present && !message.plain.present);
    assert(proto_merge(part[0 .. 3], message) == -1);
}

unittest
{
    static immutable ubyte[22] wire = [0x08, 0x96, 0x01, 0x12, 0x02, 0xAA, 0xBB, 0x1D, 1, 0, 0, 0x80, 0x21, 2, 0, 0, 0, 0, 0, 0, 0, 0x08];
    ProtoReader reader = ProtoReader(wire[0 .. 21]);
    assert(reader.next() && reader.id == 1 && reader.wire == WireType.varint && reader.value == 150);
    assert(reader.next() && reader.id == 2 && reader.wire == WireType.length_delimited && reader.bytes == wire[5 .. 7]);
    assert(reader.next() && reader.id == 3 && reader.wire == WireType.fixed32 && reader.value == 0x80000001);
    assert(reader.next() && reader.id == 4 && reader.wire == WireType.fixed64 && reader.value == 2);
    assert(!reader.next() && !reader.failed);

    foreach (end; [1, 2, 4, 6, 10, 20, 22])
    {
        reader = ProtoReader(wire[0 .. end]);
        while (reader.next()) {}
        assert(reader.failed);
        assert(!reader.next());
    }
    static immutable ubyte[2] group = [0x0B, 0x0C];
    reader = ProtoReader(group[]);
    assert(!reader.next() && reader.failed);
}

unittest
{
    ubyte[32] buffer;
    ProtoWriter writer = ProtoWriter(buffer[]);
    static immutable ubyte[2] payload = [0xAA, 0xBB];
    writer.bytes(16, payload[]);
    size_t mark = writer.length;
    writer.fixed32(2, 0x04030201);
    writer.varint(1, 300);
    writer.close(3, mark);
    static immutable ubyte[15] expected = [0x1A, 8, 0x08, 0xAC, 0x02, 0x15, 1, 2, 3, 4, 0x82, 0x01, 2, 0xAA, 0xBB];
    assert(writer.data == expected[]);
}
