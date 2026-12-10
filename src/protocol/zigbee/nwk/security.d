module protocol.zigbee.nwk.security;

version (zigbee_nwk):

import urt.crypto.aes : aes_ecb_encrypt;
import urt.endian;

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

enum ubyte[16] default_link_key = cast(ubyte[16])"ZigBeeAlliance09";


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

// frame is [header | aux | payload] with room for the MIC after it; returns the secured length
size_t secure_frame(ref const ubyte[16] key, ubyte[] frame, size_t aux_offset, size_t payload_offset, size_t payload_length, ref const AuxHeader aux)
{
    assert(frame.length >= payload_offset + payload_length + mic_length);

    ubyte[13] nonce = make_nonce(aux);
    frame[aux_offset] |= security_level;
    ccm_encrypt(key, nonce, frame[0 .. payload_offset], frame[payload_offset .. payload_offset + payload_length], frame[payload_offset + payload_length .. payload_offset + payload_length + mic_length]);
    frame[aux_offset] &= ~7;
    return payload_offset + payload_length + mic_length;
}

// frame is [header | aux | payload | MIC]; the payload is decrypted in place and its length returned, or -1
ptrdiff_t unsecure_frame(ref const ubyte[16] key, ubyte[] frame, size_t aux_offset, size_t payload_offset, ref const AuxHeader aux)
{
    if (frame.length < payload_offset + mic_length)
        return -1;
    size_t payload_length = frame.length - payload_offset - mic_length;

    ubyte[13] nonce = make_nonce(aux);
    frame[aux_offset] |= security_level;
    bool ok = ccm_decrypt(key, nonce, frame[0 .. payload_offset], frame[payload_offset .. payload_offset + payload_length], frame[payload_offset + payload_length .. $]);
    frame[aux_offset] &= ~7;
    return ok ? payload_length : -1;
}

// TODO: replace with urt.crypto.aes_ccm once it lands in urt (open-watt/urt#276)
void ccm_encrypt(ref const ubyte[16] key, ref const ubyte[13] nonce, const(ubyte)[] aad, ubyte[] text, ubyte[] mic)
{
    ubyte[16] tag = cbc_mac(key, nonce, aad, text, mic.length);
    ubyte[16] s0 = ctr_crypt(key, nonce, text);
    foreach (i; 0 .. mic.length)
        mic[i] = tag[i] ^ s0[i];
}

bool ccm_decrypt(ref const ubyte[16] key, ref const ubyte[13] nonce, const(ubyte)[] aad, ubyte[] text, const(ubyte)[] mic)
{
    ubyte[16] s0 = ctr_crypt(key, nonce, text);
    ubyte[16] tag = cbc_mac(key, nonce, aad, text, mic.length);
    ubyte diff = 0;
    foreach (i; 0 .. mic.length)
        diff |= mic[i] ^ tag[i] ^ s0[i];
    if (diff != 0)
        text[] = 0;
    return diff == 0;
}

// Matyas-Meyer-Oseas over AES-128 (Zigbee specification, B.6)
ubyte[16] mmo_hash(const(ubyte)[] message)
{
    assert(message.length < 0x2000);

    ubyte[16] hash = 0;
    ubyte[16] block = void;

    size_t offset = 0;
    for (; offset + 16 <= message.length; offset += 16)
    {
        block = message[offset .. offset + 16][0 .. 16];
        mmo_round(hash, block);
    }

    size_t rest = message.length - offset;
    block[] = 0;
    block[0 .. rest] = message[offset .. $];
    block[rest] = 0x80;
    if (rest >= 14)
    {
        mmo_round(hash, block);
        block[] = 0;
    }
    block[14 .. 16] = (cast(ushort)(message.length * 8)).nativeToBigEndian;
    mmo_round(hash, block);
    return hash;
}

// HMAC over the MMO hash (Zigbee specification, B.1.4)
ubyte[16] keyed_hash(ref const ubyte[16] key, const(ubyte)[] message)
{
    assert(message.length <= 16);

    ubyte[32] buffer = void;
    foreach (i; 0 .. 16)
        buffer[i] = key[i] ^ 0x36;
    buffer[16 .. 16 + message.length] = message[];
    ubyte[16] inner = mmo_hash(buffer[0 .. 16 + message.length]);

    foreach (i; 0 .. 16)
        buffer[i] = key[i] ^ 0x5C;
    buffer[16 .. 32] = inner;
    return mmo_hash(buffer[]);
}

// the keys a link key yields for transporting other keys (Zigbee specification, 4.5.3)
ubyte[16] derive_key(ref const ubyte[16] link_key, SecurityKeyId id)
{
    static immutable ubyte[1] transport_input = [0x00];
    static immutable ubyte[1] load_input = [0x02];
    if (id == SecurityKeyId.key_transport)
        return keyed_hash(link_key, transport_input[]);
    if (id == SecurityKeyId.key_load)
        return keyed_hash(link_key, load_input[]);
    return link_key;
}


private:

ubyte[13] make_nonce(ref const AuxHeader aux) pure
{
    ubyte[13] nonce = void;
    nonce[0 .. 8] = aux.source;
    nonce[8 .. 12] = aux.frame_counter.nativeToLittleEndian;
    nonce[12] = (aux.control & ~7) | security_level;
    return nonce;
}

void encrypt_block(const(ubyte)[] key, ref const ubyte[16] input, ref ubyte[16] output)
{
    if (aes_ecb_encrypt(key, input, output).failed)
        assert(false, "AES block encryption failed");
}

void mmo_round(ref ubyte[16] hash, ref const ubyte[16] block)
{
    ubyte[16] output = void;
    encrypt_block(hash[], block, output);
    foreach (i; 0 .. 16)
        hash[i] = output[i] ^ block[i];
}

struct CbcMac
{
nothrow @nogc:

    const(ubyte)[] key;
    ubyte[16] x;
    ubyte fill;

    void put(const(ubyte)[] data)
    {
        foreach (b; data)
        {
            x[fill++] ^= b;
            if (fill == 16)
                flush();
        }
    }

    void flush()
    {
        if (fill == 0)
            return;
        ubyte[16] input = x;
        encrypt_block(key, input, x);
        fill = 0;
    }
}

ubyte[16] cbc_mac(ref const ubyte[16] key, ref const ubyte[13] nonce, const(ubyte)[] aad, const(ubyte)[] text, size_t mic_length)
{
    ubyte[16] b0 = void;
    b0[0] = cast(ubyte)((aad.length ? 0x40 : 0) | (((mic_length - 2) / 2) << 3) | 1);
    b0[1 .. 14] = nonce;
    b0[14 .. 16] = (cast(ushort)text.length).nativeToBigEndian;

    CbcMac mac;
    mac.key = key[];
    mac.x[] = 0;
    mac.put(b0[]);
    if (aad.length)
    {
        ubyte[2] length = (cast(ushort)aad.length).nativeToBigEndian;
        mac.put(length[]);
        mac.put(aad);
        mac.flush();
    }
    mac.put(text);
    mac.flush();
    return mac.x;
}

ubyte[16] ctr_crypt(ref const ubyte[16] key, ref const ubyte[13] nonce, ubyte[] text)
{
    ubyte[16] counter = void;
    counter[0] = 1;
    counter[1 .. 14] = nonce;
    counter[14 .. 16] = 0;

    ubyte[16] s0 = void;
    encrypt_block(key[], counter, s0);

    ubyte[16] stream = void;
    for (size_t offset = 0, block = 1; offset < text.length; offset += 16, ++block)
    {
        counter[14 .. 16] = (cast(ushort)block).nativeToBigEndian;
        encrypt_block(key[], counter, stream);
        size_t n = text.length - offset < 16 ? text.length - offset : 16;
        foreach (i; 0 .. n)
            text[offset + i] ^= stream[i];
    }
    return s0;
}


unittest
{
    static immutable ubyte[16] key = [0xC0, 0xC1, 0xC2, 0xC3, 0xC4, 0xC5, 0xC6, 0xC7, 0xC8, 0xC9, 0xCA, 0xCB, 0xCC, 0xCD, 0xCE, 0xCF];
    static immutable ubyte[8] aad = [0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07];
    ubyte[23] plain = void;
    foreach (i, ref b; plain)
        b = cast(ubyte)(0x08 + i);

    // RFC 3610, packet vector #1 (L = 2, M = 8, 13-byte nonce)
    {
        static immutable ubyte[13] nonce = [0x00, 0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5];
        static immutable ubyte[31] expect = [0x58, 0x8C, 0x97, 0x9A, 0x61, 0xC6, 0x63, 0xD2, 0xF0, 0x66, 0xD0, 0xC2, 0xC0, 0xF9, 0x89, 0x80,
                                             0x6D, 0x5F, 0x6B, 0x61, 0xDA, 0xC3, 0x84, 0x17, 0xE8, 0xD1, 0x2C, 0xFD, 0xF9, 0x26, 0xE0];
        ubyte[31] text = void;
        text[0 .. 23] = plain;
        ccm_encrypt(key, nonce, aad[], text[0 .. 23], text[23 .. 31]);
        assert(text == expect);
        assert(ccm_decrypt(key, nonce, aad[], text[0 .. 23], text[23 .. 31]));
        assert(text[0 .. 23] == plain);
        text[0 .. 23] = expect[0 .. 23];
        text[3] ^= 1;
        assert(!ccm_decrypt(key, nonce, aad[], text[0 .. 23], text[23 .. 31]));
    }

    // Zigbee specification C.3.1: CCM* with the nonce a secured frame would use
    {
        static immutable ubyte[13] nonce = [0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0x03, 0x02, 0x01, 0x00, 0x06];
        static immutable ubyte[31] expect = [0x1A, 0x55, 0xA3, 0x6A, 0xBB, 0x6C, 0x61, 0x0D, 0x06, 0x6B, 0x33, 0x75, 0x64, 0x9C, 0xEF, 0x10,
                                             0xD4, 0x66, 0x4E, 0xCA, 0xD8, 0x54, 0xA8, 0x0A, 0x89, 0x5C, 0xC1, 0xD8, 0xFF, 0x94, 0x69];
        ubyte[31] text = void;
        text[0 .. 23] = plain;
        ccm_encrypt(key, nonce, aad[], text[0 .. 23], text[23 .. 31]);
        assert(text == expect);
    }

    // Zigbee specification C.5: MMO hash
    {
        static immutable ubyte[1] m1 = [0xC0];
        static immutable ubyte[16] h1 = [0xAE, 0x3A, 0x10, 0x2A, 0x28, 0xD4, 0x3E, 0xE0, 0xD4, 0xA0, 0x9E, 0x22, 0x78, 0x8B, 0x20, 0x6C];
        assert(mmo_hash(m1[]) == h1);
        static immutable ubyte[16] h2 = [0xA7, 0x97, 0x7E, 0x88, 0xBC, 0x0B, 0x61, 0xE8, 0x21, 0x08, 0x27, 0x10, 0x9A, 0x22, 0x8F, 0x2D];
        assert(mmo_hash(key[]) == h2);
    }

    // Zigbee specification C.6: keyed hash
    {
        static immutable ubyte[16] hmac_key = [0x40, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4A, 0x4B, 0x4C, 0x4D, 0x4E, 0x4F];
        static immutable ubyte[1] m1 = [0xC0];
        static immutable ubyte[16] expect = [0x45, 0x12, 0x80, 0x7B, 0xF9, 0x4C, 0xB3, 0x40, 0x0F, 0x0E, 0x2C, 0x25, 0xFB, 0x76, 0xE9, 0x99];
        assert(keyed_hash(hmac_key, m1[]) == expect);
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
