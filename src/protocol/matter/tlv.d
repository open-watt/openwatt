module protocol.matter.tlv;

version (matter):

nothrow @nogc:


// The control byte's type, without the width of a number or of a string's length.
enum TLVType : ubyte
{
    signed = 0x00,
    unsigned = 0x04,
    false_ = 0x08,
    true_ = 0x09,
    float32 = 0x0A,
    float64 = 0x0B,
    text = 0x0C,
    bytes = 0x10,
    null_ = 0x14,
    structure = 0x15,
    array = 0x16,
    list = 0x17,
    end = 0x18,
}

enum tlv_anonymous = -1;

// Walks the members of one container. For a member that is itself a container, `bytes` is its content for another reader.
struct TLVReader
{
nothrow @nogc:
    const(ubyte)[] data;

    int tag;                // the context tag, tlv_anonymous, or -2 for the profile-specific forms
    TLVType type;
    ulong value;            // numbers, with signed ones extended; floats as their bits; 1 for true
    const(ubyte)[] bytes;

    // False at the end, and from the first malformed member on.
    bool next()
    {
        if (!step() || type == TLVType.end)
        {
            data = null;
            return false;
        }
        if (type < TLVType.structure)
            return true;

        TLVReader inner = TLVReader(data);
        uint depth = 1;
        while (depth)
        {
            if (!inner.step())
            {
                data = null;
                return false;
            }
            if (inner.type == TLVType.end)
                --depth;
            else if (inner.type >= TLVType.structure)
                ++depth;
        }
        bytes = data[0 .. $ - inner.data.length - 1];
        data = inner.data;
        return true;
    }

private:
    bool step()
    {
        if (!data.length)
            return false;
        const ubyte control = data[0];
        data = data[1 .. $];

        static immutable ubyte[8] tag_widths = [0, 1, 2, 4, 2, 4, 6, 8];
        ulong number = void;
        if (!take(tag_widths[control >> 5], number))
            return false;
        tag = control < 0x20 ? tlv_anonymous : control < 0x40 ? cast(int)number : -2;

        uint t = control & 0x1F;
        if (t > TLVType.end)
            return false;
        value = t == TLVType.true_;
        bytes = null;
        if (t < 0x14 && (t & ~1) != TLVType.false_)
        {
            const uint width = 1 << (t < 0x08 || t >= 0x0C ? t & 3 : t - 8);
            if (!take(width, value))
                return false;
            if (t < TLVType.unsigned)
                value = long(value << 64 - width * 8) >> 64 - width * 8;
            if ((t & ~3) != TLVType.false_)
                t &= ~3;
            if (t >= TLVType.text)
            {
                if (value > data.length)
                    return false;
                bytes = data[0 .. cast(size_t)value];
                data = data[cast(size_t)value .. $];
            }
        }
        type = cast(TLVType)t;
        return true;
    }

    bool take(uint width, out ulong number)
    {
        if (width > data.length)
            return false;
        foreach (i; 0 .. width)
            number |= ulong(data[i]) << i * 8;
        data = data[width .. $];
        return true;
    }
}

// The first member of the message, which must be a structure, as a reader for its members.
TLVReader tlv_message(const(ubyte)[] message)
{
    TLVReader r = TLVReader(message);
    return TLVReader(r.next() && r.type == TLVType.structure ? r.bytes : null);
}


struct TLVWriter
{
nothrow @nogc:
    ubyte[] buffer;
    size_t length;
    bool failed;            // something did not fit

    void unsigned(int tag, ulong value)
        => number(TLVType.unsigned, tag, value, value > uint.max ? 3 : value > ushort.max ? 2 : value > ubyte.max ? 1 : 0);

    void signed(int tag, long value)
        => number(TLVType.signed, tag, value, value != cast(int)value ? 3 : value != cast(short)value ? 2 : value != cast(byte)value ? 1 : 0);

    void flag(int tag, bool value)
        => control(TLVType.false_ + value, tag);

    void float32(int tag, float value)
        => number(TLVType.false_, tag, *cast(uint*)&value, 2);

    void null_(int tag)
        => control(TLVType.null_, tag);

    void bytes(int tag, const(ubyte)[] value)
        => put_string(TLVType.bytes, tag, value);

    void text(int tag, const(char)[] value)
        => put_string(TLVType.text, tag, cast(const(ubyte)[])value);

    // Members that are already encoded.
    void raw(const(ubyte)[] encoded)
    {
        if (encoded.length > buffer.length - length)
            failed = true;
        else
        {
            buffer[length .. length + encoded.length] = encoded[];
            length += encoded.length;
        }
    }

    void structure(int tag = tlv_anonymous)
        => control(TLVType.structure, tag);

    void array(int tag)
        => control(TLVType.array, tag);

    void list(int tag)
        => control(TLVType.list, tag);

    void end()
        => put(TLVType.end, 1);

private:
    void put_string(uint type, int tag, const(ubyte)[] value)
    {
        number(type, tag, value.length, value.length > ubyte.max);
        raw(value);
    }

    void number(uint type, int tag, ulong value, uint width_bits)
    {
        control(type + width_bits, tag);
        put(value, 1 << width_bits);
    }

    void control(uint type, int tag)
    {
        if (tag < 0)
            put(type, 1);
        else
            put(type | 0x20 | tag << 8, 2);
    }

    void put(ulong value, uint width)
    {
        if (width > buffer.length - length)
        {
            failed = true;
            return;
        }
        foreach (i; 0 .. width)
            buffer[length++] = cast(ubyte)(value >> i * 8);
    }
}


unittest
{
    // the encoding examples in appendix A of the Matter specification
    ubyte[64] buffer;
    TLVWriter w = TLVWriter(buffer);
    w.unsigned(tlv_anonymous, 42);
    w.signed(tlv_anonymous, -17);
    w.unsigned(tlv_anonymous, 40_000);
    w.text(tlv_anonymous, "Hello!");
    w.flag(1, true);
    w.float32(tlv_anonymous, 17.9f);
    static immutable ubyte[22] expected = [
        0x04, 0x2A, 0x00, 0xEF, 0x05, 0x40, 0x9C, 0x0C, 0x06, 'H', 'e', 'l', 'l', 'o', '!', 0x29, 0x01, 0x0A, 0x33, 0x33, 0x8F, 0x41,
    ];
    assert(!w.failed && buffer[0 .. w.length] == expected);

    w = TLVWriter(buffer);
    w.structure();
    w.unsigned(0, 0x1_0000_0000);
    w.signed(1, -200);
    w.array(2);
    w.structure();
    w.end();
    w.unsigned(tlv_anonymous, 7);
    w.end();
    w.null_(3);
    w.bytes(4, expected[0 .. 2]);
    w.end();
    assert(!w.failed);

    TLVReader r = tlv_message(buffer[0 .. w.length]);
    assert(r.next() && r.tag == 0 && r.type == TLVType.unsigned && r.value == 0x1_0000_0000);
    assert(r.next() && r.tag == 1 && r.type == TLVType.signed && long(r.value) == -200);
    assert(r.next() && r.tag == 2 && r.type == TLVType.array);
    TLVReader inner = TLVReader(r.bytes);
    assert(inner.next() && inner.type == TLVType.structure && !inner.bytes.length);
    assert(inner.next() && inner.tag == tlv_anonymous && inner.value == 7 && !inner.next());
    assert(r.next() && r.tag == 3 && r.type == TLVType.null_);
    assert(r.next() && r.tag == 4 && r.type == TLVType.bytes && r.bytes == expected[0 .. 2]);
    assert(!r.next());

    // a profile-specific tag is stepped over, and a double keeps its bits
    static immutable ubyte[20] profile = [
        0xC4, 0xF1, 0xFF, 0xED, 0xDE, 0x01, 0x00, 0x2A, 0x2B, 0x05, 0x33, 0x33, 0x33, 0x33, 0x33, 0xE6, 0x31, 0x40, 0x28, 0x01,
    ];
    r = TLVReader(profile);
    assert(r.next() && r.tag == -2 && r.value == 42);
    assert(r.next() && r.tag == 5 && r.type == TLVType.float64 && r.value == 0x4031E63333333333);
    assert(r.next() && r.tag == 1 && r.type == TLVType.false_ && !r.value && !r.next());

    // every way of cutting the message short ends it
    foreach (i; 0 .. w.length)
        assert(!tlv_message(buffer[0 .. i]).data.length);
    static immutable ubyte[1] stray = [0x18];
    r = TLVReader(stray);
    assert(r.next() == false);
    static immutable ubyte[3] beyond = [0x0C, 0x06, 'H'];
    r = TLVReader(beyond);
    assert(!r.next());

    w = TLVWriter(buffer[0 .. 4]);
    w.text(tlv_anonymous, "Hello!");
    assert(w.failed);
}
