module protocol.zigbee.nwk.security;

version (zigbee_nwk):

import urt.crypto.aes : aes_ecb_encrypt;
version (unittest)
    import urt.endian;

import protocol.zigbee.nwk.frame;

nothrow @nogc:


enum mic_length = 4;

// the security level every Zigbee PRO frame is secured at (ENC-MIC-32); the wire carries zero in its place
enum ubyte security_level = 5;

enum SecurityKeyId : ubyte
{
    data = 0,
    network = 1,
    key_transport = 2,
    key_load = 3,
}

// the auxiliary header (Zigbee specification, 4.5.1): control, frame counter, then the source where the control says so,
// then the key's sequence number where the key is the network's
enum AuxField : ubyte
{
    control = 0,
    counter = 1,
    source = 5,
    key_seq = 13,
    network_end = 14,
}

enum ubyte aux_has_source = 0x20;
enum ubyte aux_network = aux_has_source | (SecurityKeyId.network << 3);
enum ubyte aux_key_transport = aux_has_source | (SecurityKeyId.key_transport << 3);

enum ubyte[16] default_link_key = cast(ubyte[16])"ZigBeeAlliance09";


// frame is [header | aux | text | MIC], secured or opened in place; false if the MIC does not match
bool crypt(ref const ubyte[16] key, ubyte[] frame, size_t aux, size_t text, const(ubyte)* source, bool open)
{
    ubyte* control = &frame[aux];
    ubyte[16] a = void;
    put(put(&a[1], source, 8), control + AuxField.counter, 4);
    a[13] = *control |= security_level;
    bool ok = ccm(key, a, frame, text, mic_length, open);
    *control &= ~7;
    return ok;
}

// CCM* with a 13 byte nonce, which nonce holds from its second byte; frame is [aad | text | MIC]
bool ccm(ref const ubyte[16] key, ref ubyte[16] nonce, ubyte[] frame, size_t text, size_t mic, bool open)
{
    size_t end = frame.length - mic;
    ubyte[16] x = void, stream = void;
    nonce[0] = cast(ubyte)(0x41 + ((mic - 2) << 2));
    nonce[14] = 0;
    nonce[15] = cast(ubyte)(end - text);
    encrypt(key, nonce, x);
    x[1] ^= cast(ubyte)text;

    nonce[0] = 1;
    nonce[15] = 0;
    size_t fill = 2;
    foreach (i; 0 .. end)
    {
        ubyte b = frame[i];
        if (i >= text)
        {
            size_t at = (i - text) & 15;
            if (at == 0)
            {
                if (fill)
                    encrypt(key, x, x);
                fill = 0;
                ++nonce[15];
                encrypt(key, nonce, stream);
            }
            ubyte other = b ^ stream[at];
            frame[i] = other;
            if (open)
                b = other;
        }
        x[fill] ^= b;
        fill = (fill + 1) & 15;
        if (!fill)
            encrypt(key, x, x);
    }
    if (fill)
        encrypt(key, x, x);

    nonce[15] = 0;
    encrypt(key, nonce, stream);
    uint differ;
    foreach (i, ref b; frame[end .. $])
    {
        ubyte tag = x[i] ^ stream[i];
        if (open)
            differ |= b ^ tag;
        else
            b = tag;
    }
    return differ == 0;
}

// Matyas-Meyer-Oseas over AES-128 (Zigbee specification, B.6), for the short messages Zigbee hashes
void mmo_hash(out ubyte[16] hash, const(ubyte)[] message)
{
    assert(message.length <= 32);

    size_t end = (message.length + 2) / 16 * 16 + 16;
    ubyte[16] block = void;
    foreach (i; 0 .. end)
    {
        uint b;
        if (i < message.length)
            b = message[i];
        else if (i == message.length)
            b = 0x80;
        else if (i >= end - 2)
            b = cast(uint)message.length << 3 >> (i & 1 ? 0 : 8);
        block[i & 15] = cast(ubyte)b;
        if ((i & 15) != 15)
            continue;
        encrypt(hash, block, hash);
        foreach (j; 0 .. 16)
            hash[j] ^= block[j];
    }
}

// HMAC over the MMO hash (Zigbee specification, B.1.4), of the one byte Zigbee ever puts through it
void keyed_hash(out ubyte[16] hash, ref const ubyte[16] key, ubyte message)
{
    ubyte[32] buffer = void;
    buffer[16] = message;
    size_t length = 17;
    ubyte pad = 0x36;
    while (true)
    {
        foreach (i; 0 .. 16)
            buffer[i] = key[i] ^ pad;
        mmo_hash(hash, buffer[0 .. length]);
        if (length == 32)
            return;
        put(&buffer[16], hash.ptr, 16);
        length = 32;
        pad = 0x5C;
    }
}

// the keys a link key yields for transporting other keys (Zigbee specification, 4.5.3)
void derive_key(out ubyte[16] key, ref const ubyte[16] link_key, SecurityKeyId id)
{
    if (id < SecurityKeyId.key_transport)
        put(key.ptr, link_key.ptr, 16);
    else
        keyed_hash(key, link_key, id == SecurityKeyId.key_transport ? 0x00 : 0x02);
}


private:

// any of the three may be the same
pragma(inline, false) void encrypt(ref const ubyte[16] key, ref const ubyte[16] input, ref ubyte[16] output)
{
    ubyte[32] copy = void;
    put(put(copy.ptr, key.ptr, 16), input.ptr, 16);
    if (aes_ecb_encrypt(copy[0 .. 16], copy[16 .. 32][0 .. 16], output).failed)
        assert(false, "AES block encryption failed");
}


// what follows spells the formats out, to build and check frames in tests
version (unittest):
public:

struct AuxHeader
{
nothrow @nogc:

    ubyte control;
    ubyte key_seq;
    uint frame_counter;
    ubyte[8] source;    // on-air order

    SecurityKeyId key_id() const pure
        => cast(SecurityKeyId)((control >> 3) & 3);
    bool extended_nonce() const pure
        => (control & 0x20) != 0;

    size_t length() const pure
        => 5 + (extended_nonce ? 8 : 0) + (key_id == SecurityKeyId.network ? 1 : 0);

    size_t parse(const(ubyte)[] data) pure
    {
        if (data.length < 5)
            return 0;
        control = data[0];
        if (data.length < length)
            return 0;
        frame_counter = data[1 .. 5][0 .. 4].littleEndianToNative!uint;
        size_t offset = 5;
        if (extended_nonce)
        {
            source = data[5 .. 13];
            offset = 13;
        }
        if (key_id == SecurityKeyId.network)
            key_seq = data[offset++];
        return offset;
    }

    size_t format(ubyte[] buffer) const pure
    {
        if (buffer.length < length)
            return 0;
        buffer[0] = control;
        buffer[1 .. 5] = frame_counter.nativeToLittleEndian;
        size_t offset = 5;
        if (extended_nonce)
        {
            buffer[5 .. 13] = source;
            offset = 13;
        }
        if (key_id == SecurityKeyId.network)
            buffer[offset++] = key_seq;
        return offset;
    }
}

size_t secure_frame(ref const ubyte[16] key, ubyte[] frame, size_t aux_offset, size_t payload_offset, size_t payload_length, ref const AuxHeader aux)
{
    size_t length = payload_offset + payload_length + mic_length;
    crypt(key, frame[0 .. length], aux_offset, payload_offset, aux.source.ptr, false);
    return length;
}

ptrdiff_t unsecure_frame(ref const ubyte[16] key, ubyte[] frame, size_t aux_offset, size_t payload_offset, ref const AuxHeader aux)
{
    if (frame.length < payload_offset + mic_length)
        return -1;
    return crypt(key, frame, aux_offset, payload_offset, aux.source.ptr, true) ? frame.length - payload_offset - mic_length : -1;
}


unittest
{
    static immutable ubyte[16] key = [0xC0, 0xC1, 0xC2, 0xC3, 0xC4, 0xC5, 0xC6, 0xC7, 0xC8, 0xC9, 0xCA, 0xCB, 0xCC, 0xCD, 0xCE, 0xCF];
    static immutable ubyte[8] aad = [0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07];
    ubyte[23] plain = void;
    foreach (i, ref b; plain)
        b = cast(ubyte)(0x08 + i);

    static bool run(ref const ubyte[13] nonce, ubyte[] frame, bool open)
    {
        ubyte[16] a = void;
        a[1 .. 14] = nonce;
        return ccm(key, a, frame, aad.length, 8, open);
    }
    ubyte[39] text = void;
    text[0 .. 8] = aad;

    // RFC 3610, packet vector #1 (L = 2, M = 8, 13-byte nonce)
    {
        static immutable ubyte[13] nonce = [0x00, 0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5];
        static immutable ubyte[31] expect = [0x58, 0x8C, 0x97, 0x9A, 0x61, 0xC6, 0x63, 0xD2, 0xF0, 0x66, 0xD0, 0xC2, 0xC0, 0xF9, 0x89, 0x80,
                                             0x6D, 0x5F, 0x6B, 0x61, 0xDA, 0xC3, 0x84, 0x17, 0xE8, 0xD1, 0x2C, 0xFD, 0xF9, 0x26, 0xE0];
        text[8 .. 31] = plain;
        assert(run(nonce, text[], false));
        assert(text[8 .. 39] == expect);
        assert(run(nonce, text[], true));
        assert(text[8 .. 31] == plain);
        text[8 .. 39] = expect;
        text[11] ^= 1;
        assert(!run(nonce, text[], true));
    }

    // Zigbee specification C.3.1: CCM* with the nonce a secured frame would use
    {
        static immutable ubyte[13] nonce = [0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0x03, 0x02, 0x01, 0x00, 0x06];
        static immutable ubyte[31] expect = [0x1A, 0x55, 0xA3, 0x6A, 0xBB, 0x6C, 0x61, 0x0D, 0x06, 0x6B, 0x33, 0x75, 0x64, 0x9C, 0xEF, 0x10,
                                             0xD4, 0x66, 0x4E, 0xCA, 0xD8, 0x54, 0xA8, 0x0A, 0x89, 0x5C, 0xC1, 0xD8, 0xFF, 0x94, 0x69];
        text[8 .. 31] = plain;
        assert(run(nonce, text[], false));
        assert(text[8 .. 39] == expect);
    }

    // Zigbee specification C.5: MMO hash
    {
        static immutable ubyte[1] m1 = [0xC0];
        static immutable ubyte[16] h1 = [0xAE, 0x3A, 0x10, 0x2A, 0x28, 0xD4, 0x3E, 0xE0, 0xD4, 0xA0, 0x9E, 0x22, 0x78, 0x8B, 0x20, 0x6C];
        static immutable ubyte[16] h2 = [0xA7, 0x97, 0x7E, 0x88, 0xBC, 0x0B, 0x61, 0xE8, 0x21, 0x08, 0x27, 0x10, 0x9A, 0x22, 0x8F, 0x2D];
        ubyte[16] hash;
        mmo_hash(hash, m1[]);
        assert(hash == h1);
        mmo_hash(hash, key[]);
        assert(hash == h2);
    }

    // Zigbee specification C.6: keyed hash
    {
        static immutable ubyte[16] hmac_key = [0x40, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4A, 0x4B, 0x4C, 0x4D, 0x4E, 0x4F];
        static immutable ubyte[16] expect = [0x45, 0x12, 0x80, 0x7B, 0xF9, 0x4C, 0xB3, 0x40, 0x0F, 0x0E, 0x2C, 0x25, 0xFB, 0x76, 0xE9, 0x99];
        ubyte[16] hash;
        keyed_hash(hash, hmac_key, 0xC0);
        assert(hash == expect);
    }

    // a network-key secured frame: the control byte travels with a zeroed level, tampering fails the MIC
    {
        AuxHeader aux;
        aux.control = 0x28;
        aux.frame_counter = 0x01020304;
        aux.source = [1, 2, 3, 4, 5, 6, 7, 8];
        aux.key_seq = 3;
        assert(aux.key_id == SecurityKeyId.network && aux.extended_nonce && aux.length == 14);

        ubyte[64] frame = void;
        frame[0 .. 8] = aad;
        assert(aux.format(frame[8 .. $]) == 14);
        frame[22 .. 45] = plain;
        assert(secure_frame(key, frame[], 8, 22, 23, aux) == 49);
        assert(frame[8] == 0x28 && frame[22 .. 45] != plain);

        AuxHeader parsed;
        assert(parsed.parse(frame[8 .. 49]) == 14);
        assert(parsed.frame_counter == 0x01020304 && parsed.key_seq == 3 && parsed.source == aux.source);
        ubyte[49] copy = frame[0 .. 49];
        assert(unsecure_frame(key, copy[], 8, 22, parsed) == 23);
        assert(copy[22 .. 45] == plain);

        copy = frame[0 .. 49];
        copy[2] ^= 0x80;
        assert(unsecure_frame(key, copy[], 8, 22, parsed) == -1);
        assert(parsed.parse(frame[8 .. 20]) == 0);
    }
}
