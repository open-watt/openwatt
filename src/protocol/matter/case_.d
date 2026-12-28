// Our side of CASE, which agrees the keys for a session with a device that is on our fabric.
module protocol.matter.case_;

version (matter):

import urt.crypto.aes_ccm;
import urt.crypto.ecdsa;
import urt.crypto.hkdf;
import urt.crypto.p256;
import urt.crypto.random;
import urt.digest.sha;

import protocol.matter.channel : SessionKeys;
import protocol.matter.fabric;
import protocol.matter.tlv;

nothrow @nogc:


struct Case
{
nothrow @nogc:
    ushort peer_session;

    // These write our next message, and return its length, or 0 when the session cannot go on.
    size_t sigma1(ref const Fabric fabric, ulong peer, ushort local_session, ubyte[] output)
    {
        ubyte[32] random = void;
        if (!crypto_random_bytes(random) || !crypto_random_bytes(_key) || !p256_public_key(_key, _public))
            return 0;
        const ubyte[32] destination = fabric.destination(random, peer);
        TLVWriter w = TLVWriter(output);
        w.structure();
        w.bytes(1, random);
        w.unsigned(2, local_session);
        w.bytes(3, destination);
        w.bytes(4, _public);
        w.end();

        sha_init(_transcript);
        sha_update(_transcript, output[0 .. w.length]);
        return w.length;
    }

    // Decrypts part of sigma2 in place.
    size_t sigma3(ref const Fabric fabric, ulong peer, ubyte[] sigma2, ubyte[] output)
    {
        const(ubyte)[] random, public_key, sealed;
        TLVReader r = tlv_message(sigma2);
        while (r.next())
        {
            if (r.tag == 1)
                random = r.bytes;
            else if (r.tag == 2)
                peer_session = cast(ushort)r.value;
            else if (r.tag == 3)
                public_key = r.bytes;
            else if (r.tag == 4)
                sealed = r.bytes;
        }
        if (random.length != 32 || public_key.length != 65 || sealed.length < 16 || !peer_session ||
            !p256_ecdh(_key, public_key[0 .. 65], _shared))
            return 0;

        ubyte[16 + 32 + 65 + 32] salt = void;
        salt[16 .. 48] = random[];
        salt[48 .. 113] = public_key[];
        ubyte[16] key = void;
        derive(fabric, salt, "Sigma2", key);
        sha_update(_transcript, sigma2);

        ubyte[] plain = sigma2[sealed.ptr - sigma2.ptr .. $][0 .. sealed.length];
        if (!aes_ccm(key, sigma2_nonce, plain, 0, 16, true))
            return 0;
        const(ubyte)[] certificate, signature;
        r = tlv_message(plain[0 .. $ - 16]);
        while (r.next())
        {
            if (r.tag == 1)
                certificate = r.bytes;
            else if (r.tag == 3)
                signature = r.bytes;
        }
        if (signature.length != 64)
            return 0;

        // We issued the device's certificate, so take its key from there and see that issuing it again gives the same one.
        P256Point peer_key = void;
        ubyte[max_certificate] buffer = void;
        const(ubyte)[] claimed;
        r = tlv_message(certificate);
        while (r.next())
        {
            if (r.tag == 9)
                claimed = r.bytes;
        }
        if (claimed.length != 65)
            return 0;
        peer_key = claimed[0 .. 65];
        if (fabric.node_certificate(peer, peer_key, buffer) != certificate)
            return 0;
        ubyte[32] hash = signed_hash(certificate, public_key[0 .. 65], _public);
        if (!ecdsa_p256_verify(peer_key, hash, signature[0 .. 64]))
            return 0;

        const(ubyte)[] ours = fabric.our_certificate(buffer);
        hash = signed_hash(ours, _public, public_key[0 .. 65]);
        ubyte[64] our_signature = void;
        if (!ecdsa_p256_sign(fabric.key, hash, our_signature))
            return 0;

        // The sealed part is built in place, behind its own header and with room for the tag.
        enum header = 5;
        TLVWriter w = TLVWriter(output[header .. $ - 17]);
        w.structure();
        w.bytes(1, ours);
        w.bytes(3, our_signature);
        w.end();
        if (w.failed)
            return 0;
        const size_t length = w.length + 16;
        output[0] = 0x15;
        output[1] = 0x31;
        output[2] = 1;
        output[3] = cast(ubyte)length;
        output[4] = cast(ubyte)(length >> 8);
        output[header + length] = 0x18;
        derive(fabric, salt[0 .. 48], "Sigma3", key);
        if (!aes_ccm(key, sigma3_nonce, output[header .. header + length], 0, 16, false))
            return 0;
        sha_update(_transcript, output[0 .. header + length + 1]);
        return header + length + 1;
    }

    void keys(ref const Fabric fabric, ref SessionKeys keys)
    {
        ubyte[48] salt = void;
        derive(fabric, salt, "SessionKeys", keys);
    }

private:
    ubyte[32] _key;
    P256Point _public;
    ubyte[32] _shared;
    SHA256Context _transcript;

    // The salt starts with the fabric's group key and ends with the hash of the messages so far.
    void derive(ref const Fabric fabric, ubyte[] salt, string info, ubyte[] output)
    {
        SHA256Context t = _transcript;
        const ubyte[32] hash = sha_finalise(t);
        salt[0 .. 16] = fabric.identity_key;
        salt[$ - 32 .. $] = hash;
        hkdf_sha256(salt, _shared, info, output);
    }
}


package:

static immutable ubyte[13] sigma2_nonce = ['N', 'C', 'A', 'S', 'E', '_', 'S', 'i', 'g', 'm', 'a', '2', 'N'];
static immutable ubyte[13] sigma3_nonce = ['N', 'C', 'A', 'S', 'E', '_', 'S', 'i', 'g', 'm', 'a', '3', 'N'];

// What each side signs: its certificate, then its session key and the other's.
ubyte[32] signed_hash(const(ubyte)[] certificate, ref const P256Point sender, ref const P256Point receiver)
{
    ubyte[max_certificate + 2 * 68 + 8] buffer = void;
    TLVWriter w = TLVWriter(buffer);
    w.structure();
    w.bytes(1, certificate);
    w.bytes(3, sender);
    w.bytes(4, receiver);
    w.end();
    return sha256(buffer[0 .. w.length]);
}
