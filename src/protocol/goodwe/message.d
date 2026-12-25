module protocol.goodwe.message;

version (goodwe):

import urt.mem : memmove;

nothrow @nogc:


struct AA55Message
{
nothrow @nogc:
    const(ubyte)[] payload;
    ubyte source;
    ubyte destination;
    ubyte control;
    ubyte function_code;

    static bool decode(const(ubyte)[] data, out AA55Message message) pure
    {
        if (data.length < 9 || data[0] != 0xAA || data[1] != 0x55 || data.length != 9 + data[6])
            return false;
        ushort sum;
        foreach (b; data[0 .. $ - 2])
            sum += b;
        if (data[$ - 2] != sum >> 8 || data[$ - 1] != (sum & 0xFF))
            return false;
        message = AA55Message(data[7 .. $ - 2], data[2], data[3], data[4], data[5]);
        return true;
    }

    size_t encode(ubyte[] buffer) const pure
    {
        if (payload.length > ubyte.max || buffer.length < payload.length + 9)
            return 0;
        // payload may be a slice of buffer
        if (payload.length)
            memmove(buffer.ptr + 7, payload.ptr, payload.length);
        buffer[0] = 0xAA;
        buffer[1] = 0x55;
        buffer[2] = source;
        buffer[3] = destination;
        buffer[4] = control;
        buffer[5] = function_code;
        buffer[6] = cast(ubyte)payload.length;
        ushort sum;
        foreach (b; buffer[0 .. 7 + payload.length])
            sum += b;
        buffer[7 + payload.length] = cast(ubyte)(sum >> 8);
        buffer[8 + payload.length] = cast(ubyte)sum;
        return payload.length + 9;
    }
}

unittest
{
    immutable ubyte[9] identity = [0xAA, 0x55, 0xC0, 0x7F, 1, 2, 0, 2, 0x41];
    AA55Message message;
    assert(AA55Message.decode(identity, message));
    assert(message.source == 0xC0 && message.destination == 0x7F && message.control == 1 && message.function_code == 2 && message.payload.length == 0);
    ubyte[265] buffer;
    assert(message.encode(buffer) == identity.length && buffer[0 .. identity.length] == identity);
    buffer[] = 0xEE;
    message = AA55Message(null, 0xC0, 0x7F, 1, 2);
    assert(message.encode(buffer) == identity.length && buffer[0 .. identity.length] == identity);
    foreach (n; 0 .. identity.length)
        assert(!AA55Message.decode(identity[0 .. n], message));
    foreach (i; 0 .. identity.length)
    {
        buffer[0 .. identity.length] = identity;
        buffer[i] ^= 1;
        assert(!AA55Message.decode(buffer[0 .. identity.length], message));
    }
    buffer[0 .. identity.length] = identity;
    assert(!AA55Message.decode(buffer[0 .. identity.length + 1], message));
    ubyte[256] payload;
    payload[] = 0xFF;
    message = AA55Message(payload[0 .. 255], 0x7F, 0xC0, 3, 0x81);
    assert(message.encode(buffer[0 .. 263]) == 0);
    assert(message.encode(buffer) == 264);
    assert(buffer[262] == 0x01 && buffer[263] == 0xC2);
    assert(AA55Message.decode(buffer[0 .. 264], message) && message.payload == payload[0 .. 255]);
    assert(!AA55Message.decode(buffer[0 .. 263], message));
    assert(!AA55Message.decode(buffer, message));
    message.payload = payload;
    assert(message.encode(buffer) == 0);
}

unittest
{
    immutable ubyte[5] payload = [1, 2, 3, 4, 5];
    immutable ubyte[14] expected = [0xAA, 0x55, 0x7F, 0xC0, 1, 0x82, 5, 1, 2, 3, 4, 5, 2, 0xD5];
    ubyte[24] buffer;
    foreach (offset; 0 .. buffer.length - payload.length + 1)
    {
        buffer[] = 0xEE;
        buffer[offset .. offset + payload.length] = payload;
        AA55Message message = AA55Message(buffer[offset .. offset + payload.length], 0x7F, 0xC0, 1, 0x82);
        assert(message.encode(buffer[0 .. expected.length - 1]) == 0);
        assert(buffer[offset .. offset + payload.length] == payload);
        assert(message.encode(buffer) == expected.length && buffer[0 .. expected.length] == expected);
        assert(AA55Message.decode(buffer[0 .. expected.length], message) && message.payload == payload);
    }
}
