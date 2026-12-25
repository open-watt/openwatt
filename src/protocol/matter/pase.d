// Pairing with a passcode: our side of PASE, which agrees the keys to commission a device with.
module protocol.matter.pase;

version (matter):

import urt.crypto.hkdf;
import urt.crypto.pbkdf2;
import urt.crypto.random;
import urt.crypto.spake2p;
import urt.digest.sha;

import protocol.matter.channel : SessionKeys;
import protocol.matter.tlv;

nothrow @nogc:


struct Pase
{
nothrow @nogc:
    ushort peer_session;

    // These write our next message, and return its length, or 0 when the pairing cannot go on.
    size_t request(ushort local_session, ubyte[] output)
    {
        _spake = Spake2p.init;
        if (!crypto_random_bytes(_random))
            return 0;
        TLVWriter w = TLVWriter(output);
        w.structure();
        w.bytes(1, _random);
        w.unsigned(2, local_session);
        w.unsigned(3, 0);       // the default passcode
        w.flag(4, false);       // we want the parameters
        w.end();

        sha_init(_context);
        sha_update(_context, "CHIP PAKE V1 Commissioning");
        sha_update(_context, output[0 .. w.length]);
        return w.length;
    }

    // Takes the device's parameters. The key derivation they ask for follows, in as many calls to derive() as it needs.
    // This must stay where it is until that is done.
    bool parameters(const(ubyte)[] response, uint passcode)
    {
        bool answers_us;
        uint iterations;
        const(ubyte)[] salt;
        TLVReader r = tlv_message(response);
        while (r.next())
        {
            if (r.tag == 1)
                answers_us = r.bytes == _random;
            else if (r.tag == 3)
                peer_session = cast(ushort)r.value;
            else if (r.tag == 4)
            {
                TLVReader p = TLVReader(r.bytes);
                while (p.next())
                {
                    if (p.tag == 1)
                        iterations = cast(uint)p.value;
                    else if (p.tag == 2)
                        salt = p.bytes;
                }
            }
        }
        if (!answers_us || !peer_session || iterations < 1000 || iterations > 100_000 || salt.length < 16 || salt.length > 32)
            return false;

        sha_update(_context, response);
        foreach (i, ref b; _password)
            b = cast(ubyte)(passcode >> i * 8);
        _salt[0 .. salt.length] = salt[];
        return _kdf.begin(_password, _salt[0 .. salt.length], iterations, _hash).succeeded;
    }

    // True once the keys are derived.
    bool derive(uint rounds)
        => _kdf.step(rounds);

    size_t pake1(ubyte[] output)
    {
        const ubyte[32] context = sha_finalise(_context);
        if (!_spake.begin_prover(_hash, context))
            return 0;
        return put_bytes(output, _spake.share);
    }

    size_t pake3(const(ubyte)[] pake2, ubyte[] output)
    {
        const(ubyte)[] share, confirm;
        TLVReader r = tlv_message(pake2);
        while (r.next())
        {
            if (r.tag == 1)
                share = r.bytes;
            else if (r.tag == 2)
                confirm = r.bytes;
        }
        if (share.length != 65 || confirm.length != 32 || !_spake.finish(share[0 .. 65]) || !_spake.verify(confirm[0 .. 32]))
            return 0;
        return put_bytes(output, _spake.confirm);
    }

    // False until the device has proved that it knows the passcode.
    bool keys(ref SessionKeys keys)
    {
        const secret = _spake.key;
        if (!secret.length)
            return false;
        hkdf_sha256(null, secret, "SessionKeys", keys);
        return true;
    }

package:
    ubyte[32] _random;

private:
    SHA256Context _context;
    Spake2p _spake;
    Pbkdf2Sha256 _kdf;
    ubyte[4] _password;
    ubyte[32] _salt;
    ubyte[80] _hash;

    static size_t put_bytes(ubyte[] output, const(ubyte)[] bytes)
    {
        TLVWriter w = TLVWriter(output);
        w.structure();
        w.bytes(1, bytes);
        w.end();
        return w.length;
    }
}
