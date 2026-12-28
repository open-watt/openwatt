module protocol.thread.tmf;

version (thread):

import urt.endian;

nothrow @nogc:


// The requests that the devices of a network make of each other: CoAP (RFC 7252) on a port of its own.

enum ushort tmf_port = 61631;

enum CoapType : ubyte
{
    confirmable,
    non_confirmable,
    acknowledgement,
}

enum CoapCode : ubyte
{
    post = 0x02,
    changed = 0x44,
}

enum TmfTlv : ubyte
{
    target = 0,
    rloc16 = 2,
    mesh_iid = 3,
    status = 4,
    network_data = 10,
}

struct TmfMessage
{
    CoapType type;
    CoapCode code;
    ushort id;
    const(ubyte)[] token;
    char[2] resource;               // the path is /a/ and these
    const(ubyte)[] payload;
}

enum size_t max_tmf_header = 18;

bool tmf_parse(const(ubyte)[] bytes, out TmfMessage message) pure
{
    if (bytes.length < 4 || bytes[0] >> 6 != 1)
        return false;
    size_t at = 4 + (bytes[0] & 15);
    if (at > 12 || bytes.length < at)
        return false;
    message.type = cast(CoapType)(bytes[0] >> 4 & 3);
    message.code = cast(CoapCode)bytes[1];
    message.id = bytes[2 .. 4].bigEndianToNative!ushort;
    message.token = bytes[4 .. at];

    uint option, segments;
    while (at < bytes.length)
    {
        uint head = bytes[at++];
        if (head == 0xFF)
        {
            message.payload = bytes[at .. $];
            break;
        }
        uint[2] field = [head >> 4, head & 15];     // the option's number, less the one before's, and its length
        foreach (ref f; field)
        {
            if (f > 13 || f == 13 && at == bytes.length)
                return false;
            if (f == 13)
                f += bytes[at++];
        }
        option += field[0];
        if (bytes.length < at + field[1])
            return false;
        if (option == uri_path)
        {
            if (segments == 0 ? field[1] != 1 || bytes[at] != 'a' : segments > 1 || field[1] != 2)
                return false;
            if (segments++)
                message.resource = cast(const(char)[])bytes[at .. at + 2];
        }
        at += field[1];
    }
    return true;
}

// writes what goes before the payload, and returns its length
size_t tmf_header(ref const TmfMessage message, ref ubyte[max_tmf_header] to) pure
{
    to[0] = cast(ubyte)(0x40 | message.type << 4 | message.token.length);
    to[1] = message.code;
    to[2 .. 4] = message.id.nativeToBigEndian;
    size_t length = 4 + message.token.length;
    to[4 .. length] = message.token[];
    if (message.code == CoapCode.post)
    {
        to[length] = uri_path << 4 | 1;
        to[length + 1] = 'a';
        to[length + 2] = 2;
        to[length + 3 .. length + 5] = cast(const(ubyte)[])message.resource;
        length += 5;
    }
    if (message.payload.length)
        to[length++] = 0xFF;
    return length;
}


private:

enum uint uri_path = 11;


unittest
{
    static immutable ubyte[2] token = [7, 8];
    static immutable ubyte[3] payload = [TmfTlv.status, 1, 1];
    TmfMessage sent = TmfMessage(CoapType.non_confirmable, CoapCode.post, 0x1234, token[], "aq", payload[]), heard;
    ubyte[max_tmf_header + payload.length] bytes;
    size_t length = tmf_header(sent, bytes[0 .. max_tmf_header]);
    static immutable ubyte[12] expected = [0x52, 0x02, 0x12, 0x34, 7, 8, 0xB1, 'a', 0x02, 'a', 'q', 0xFF];
    assert(bytes[0 .. length] == expected[]);
    bytes[length .. length + payload.length] = payload[];
    assert(tmf_parse(bytes[0 .. length + payload.length], heard));
    assert(heard.type == sent.type && heard.code == sent.code && heard.id == sent.id && heard.token == token[] && heard.resource == "aq" && heard.payload == payload[]);

    // options besides the path are passed over, and a message cut inside any part is refused
    static immutable ubyte[17] options = [0x40, 0x02, 0, 1, 0x31, 'h', 0x81, 'a', 0x02, 'a', 'n', 0x10, 0xD1, 0x05, 9, 0xFF, 5];
    assert(tmf_parse(options[], heard) && heard.resource == "an" && heard.payload == options[16 .. 17]);
    static immutable ubyte[8] cuts = [3, 5, 7, 9, 10, 13, 14, 2];
    foreach (cut; cuts)
        assert(!tmf_parse(options[0 .. cut], heard));
    static immutable ubyte[8] elsewhere = [0x40, 0x02, 0, 1, 0xB1, 'c', 0x01, 'x'];
    assert(!tmf_parse(elsewhere[], heard));
}
