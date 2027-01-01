// Our fabric: the root key that every device on it trusts, and the certificates we issue with that key.
module protocol.matter.fabric;

version (matter):

import urt.crypto.ecdsa;
import urt.crypto.hkdf;
import urt.crypto.p256;
import urt.digest.hmac;
import urt.digest.sha;
import urt.string.ascii : hex_digits;

import manager.secret : secure_zero;

nothrow @nogc:


enum max_certificate = 288;

struct Fabric
{
nothrow @nogc:
    ulong id;               // also the root's own identifier
    ulong node;             // us
    ubyte[32] key;          // ours, not the root's
    ubyte[16] epoch_key;
    ubyte[16] identity_key; // the operational group key derived from it
    ubyte[8] compressed;    // the fabric's name in mDNS

    // Everything comes from the secret, so whoever holds it controls every device on the fabric.
    void derive(const(char)[] secret)
    {
        ubyte[96] material = void;
        scope (exit) secure_zero(material);
        hkdf_sha256(null, cast(const(ubyte)[])secret, "OpenWatt Matter fabric", material);
        _root_key = material[0 .. 32];
        key = material[32 .. 64];
        epoch_key = material[64 .. 80];
        id = node_id(material[80 .. 88]);
        node = node_id(material[88 .. 96]);
        p256_public_key(_root_key, _root_public);
        p256_public_key(key, _public);
        derive_identity();
    }

    const(ubyte)[] root_certificate(ref ubyte[max_certificate] buffer) const
        => encode(root_tbs, root_tlv, id, _root_public, buffer);

    const(ubyte)[] our_certificate(ref ubyte[max_certificate] buffer) const
        => encode(node_tbs, node_tlv, node, _public, buffer);

    const(ubyte)[] node_certificate(ulong node, ref const P256Point public_key, ref ubyte[max_certificate] buffer) const
        => encode(node_tbs, node_tlv, node, public_key, buffer);

    // The signature may have been made by an older signer. All other fields must match exactly.
    bool verify_node(ulong node, ref const P256Point public_key, const(ubyte)[] certificate, ref ubyte[max_certificate] buffer) const
    {
        if (certificate.length < 65)
            return false;
        const signature = certificate[$ - 65 .. $ - 1];
        return encode(node_tbs, node_tlv, node, public_key, buffer, signature) == certificate;
    }

    // Names a node of this fabric to that node, without telling others which.
    ubyte[32] destination(ref const ubyte[32] random, ulong node) const
    {
        const ulong[2] ids = [id, node];
        HMACContext!SHA256Context h;
        hmac_init(h, identity_key);
        hmac_update(h, random);
        hmac_update(h, _root_public);
        hmac_update(h, ids);
        return hmac_finalise(h);
    }

private:
    ubyte[32] _root_key;
    P256Point _root_public, _public;

    void derive_identity()
    {
        ubyte[8] salt = void;
        foreach (i, ref b; salt)
            b = cast(ubyte)(id >> 56 - i * 8);
        hkdf_sha256(salt, _root_public[1 .. 65], "CompressedFabric", compressed);
        hkdf_sha256(compressed, epoch_key, "GroupKey v1.0", identity_key);
    }

    const(ubyte)[] encode(string tbs, string tlv, ulong subject, ref const P256Point public_key, ref ubyte[max_certificate] buffer,
                          const(ubyte)[] received = null) const
    {
        ubyte[64] signature = void;
        ubyte[20] subject_key = key_id(public_key), root_key = key_id(_root_public);
        const(ubyte)[][7] parts = [
            (cast(const(ubyte)*)&id)[0 .. 8], (cast(const(ubyte)*)&subject)[0 .. 8], null,
            public_key, subject_key, root_key, signature,
        ];

        // the signature covers the X.509 form, which is longer than the buffer
        ubyte[512] x509 = void;
        const ubyte[32] hash = sha256(fill(tbs, parts, x509));
        if (received.length)
        {
            signature = received[0 .. 64];
            if (!ecdsa_p256_verify(_root_public, hash, signature))
                return null;
        }
        else if (!ecdsa_p256_sign(_root_key, hash, signature))
            return null;
        return fill(tlv, parts, buffer);
    }
}

version (BigEndian)
    static assert(false, "identifiers are used as little-endian bytes");

// An operational node identifier that needs all eight bytes, so it has only one encoding.
ulong node_id(ref const ubyte[8] random) pure
{
    ulong r = 0;
    foreach (b; random)
        r = r << 8 | b;
    return r & 0x7FFF_FFFF_FFFF_FFFF | 0x4000_0000_0000_0000;
}

ubyte[32] sha256(const(void)[] data)
{
    SHA256Context ctx;
    sha_init(ctx);
    sha_update(ctx, data);
    return sha_finalise(ctx);
}


private:

ubyte[20] key_id(ref const P256Point public_key)
{
    SHA1Context ctx;
    sha_init(ctx);
    sha_update(ctx, public_key);
    return sha_finalise(ctx);
}

// Copies the template. F0 to F6 stand for a part, and F8 and F9 for an identifier in hexadecimal text.
const(ubyte)[] fill(string template_, ref const(ubyte)[][7] parts, ubyte[] output) pure
{
    size_t n = 0;
    foreach (ubyte b; cast(const(ubyte)[])template_)
    {
        if (b >= 0xF8 && b < 0xFA)
        {
            foreach_reverse (c; parts[b - 0xF8])
            {
                output[n++] = hex_digits[c >> 4];
                output[n++] = hex_digits[c & 15];
            }
        }
        else if (b >= 0xF0 && b < 0xF7)
        {
            const part = parts[b - 0xF0];
            output[n .. n + part.length] = part[];
            n += part.length;
        }
        else
            output[n++] = b;
    }
    return output[0 .. n];
}

// Parts: F0 the fabric and root identifier, F1 the subject's, F3 the public key, F4 its key identifier, F5 the root's, F6 the signature.
// Certificates are valid from 2021 and never expire, because a device may not know the time.

enum tbs_start = x"A0 03 02 01 02" ~                                            // version 3
    x"02 09 01 F1" ~                                                            // serial number
    x"30 0A 06 08 2A 86 48 CE 3D 04 03 02" ~                                    // ECDSA with SHA-256
    x"30 22 31 20 30 1E 06 0A 2B 06 01 04 01 82 A2 7C 01 04 0C 10 F8" ~         // issuer: the root
    x"30 20 17 0D" ~ "210101000000Z" ~ x"18 0F" ~ "99991231235959Z";
enum tbs_key = x"30 59 30 13 06 07 2A 86 48 CE 3D 02 01 06 08 2A 86 48 CE 3D 03 01 07 03 42 00 F3";
enum tbs_key_ids = x"30 1D 06 03 55 1D 0E 04 16 04 14 F4" ~ x"30 1F 06 03 55 1D 23 04 18 30 16 80 14 F5";

enum root_tbs = x"30 82 01 46" ~ tbs_start ~
    x"30 22 31 20 30 1E 06 0A 2B 06 01 04 01 82 A2 7C 01 04 0C 10 F9" ~ tbs_key ~
    x"A3 63 30 61" ~
    x"30 0F 06 03 55 1D 13 01 01 FF 04 05 30 03 01 01 FF" ~                     // a certificate authority
    x"30 0E 06 03 55 1D 0F 01 01 FF 04 04 03 02 01 06" ~ tbs_key_ids;           // that signs certificates

enum node_tbs = x"30 82 01 89" ~ tbs_start ~
    x"30 44 31 20 30 1E 06 0A 2B 06 01 04 01 82 A2 7C 01 01 0C 10 F9" ~         // the node
    x"31 20 30 1E 06 0A 2B 06 01 04 01 82 A2 7C 01 05 0C 10 F8" ~ tbs_key ~     // on the fabric
    x"A3 81 83 30 81 80" ~
    x"30 0C 06 03 55 1D 13 01 01 FF 04 02 30 00" ~
    x"30 0E 06 03 55 1D 0F 01 01 FF 04 04 03 02 07 80" ~                        // signs messages
    x"30 20 06 03 55 1D 25 01 01 FF 04 16 30 14 06 08 2B 06 01 05 05 07 03 02 06 08 2B 06 01 05 05 07 03 01" ~ tbs_key_ids;

// The same fields in Matter's own encoding.
enum tlv_start = x"15 30 01 09 01 F1 24 02 01 37 03 27 14 F0 18 26 04 80 22 81 27 24 05 00";
enum tlv_key = x"24 07 01 24 08 01 30 09 41 F3 37 0A";
enum tlv_end = x"30 04 14 F4 30 05 14 F5 18 30 0B 40 F6 18";

enum root_tlv = tlv_start ~ x"37 06 27 14 F1 18" ~ tlv_key ~ x"35 01 29 01 18 24 02 60" ~ tlv_end;
enum node_tlv = tlv_start ~ x"37 06 27 11 F1 27 15 F0 18" ~ tlv_key ~ x"35 01 28 01 18 24 02 01 36 03 04 02 04 01 18" ~ tlv_end;


unittest
{
    import urt.encoding : HexDecode;

    // the worked examples in sections 4.3.2.2 and 4.14.2.4.1 of the Matter specification
    Fabric f;
    f.id = 0x2906C908D115D362;
    f._root_public = HexDecode!"044a9f42b1ca4840d37292bbc7f6a7e11e22200c976fc900dbc98a7a383a641cb8254a2e56d4e295a847943b4e3897c4a773e930277b4d9fbede8a052686bfacfa";
    f.derive_identity();
    f.identity_key = HexDecode!"9bc61cd9c62a2df6d64dfcaa9dc472d4";
    immutable random = HexDecode!"7e171231568dfa17206b3accf8faec2f4d21b580113196f47c7c4deb810a73dc";
    assert(f.destination(random, 0xCD5544AA7B13EF14) == HexDecode!"dc35dd5fc9134cc5544538c9c3fc4297c1ec3370c839136a80e10796451d4c53");

    // Independently signed with OpenSSL via Python cryptography.
    f.derive("an example secret for testing");
    ubyte[32] key = 0x31;
    P256Point public_key = void;
    p256_public_key(key, public_key);
    ubyte[max_certificate] buffer = void;
    assert(sha256(f.root_certificate(buffer)) == HexDecode!"2cb2726e9a0ccf17d78df24b5d4ca7ac24061f7ae60b4aaa7afec1a841879435");
    enum ulong peer = 0x4142434445464748;
    const size_t n = f.node_certificate(peer, public_key, buffer).length;
    auto cert = buffer[0 .. n];
    assert(sha256(cert) == HexDecode!"bd42fd1449b060cdb05e1780a0eb121352f630dd4dd2c5bb0d1ebe0d6020bd58");
    ubyte[max_certificate] scratch = void;
    assert(f.verify_node(peer, public_key, cert, scratch));

    // The same device before switching to RFC 6979.
    static immutable ubyte[64] previous = HexDecode!"2eb21dbc56026ce762a6feb295dc81d4f813dfcda11721944246000fb4eb35c817ab6d5a09be4add88b7bfc0036c93d634c9b62661fa04a0e36ecfe41b3f7c7c";
    cert[$ - 65 .. $ - 1] = previous[];
    assert(sha256(cert) == HexDecode!"80801247502d4e5adba3714109a865a114dcfc22399febfb60330f7b9fe9a4c3");
    assert(f.verify_node(peer, public_key, cert, scratch));
    assert(!f.verify_node(peer + 1, public_key, cert, scratch));
    cert[5] ^= 1;
    assert(!f.verify_node(peer, public_key, cert, scratch));
    cert[5] ^= 1;
    cert[$ - 2] ^= 1;
    assert(!f.verify_node(peer, public_key, cert, scratch));
}
