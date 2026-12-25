// The device's side of pairing and of a session, for testing ours. It frames its packets separately from Channel,
// so the two agree only if both follow the specification or share a mistake: a device we did not write is the real test.
module protocol.matter.test_device;

version (matter):
version (unittest):

import urt.crypto.aes_ccm;
import urt.crypto.ecdsa;
import urt.crypto.hkdf;
import urt.crypto.p256;
import urt.crypto.pbkdf2;
import urt.crypto.random;
import urt.crypto.spake2p;
import urt.digest.sha;
import urt.inet;
import urt.time;

import protocol.matter.case_;
import protocol.matter.channel;
import protocol.matter.fabric;
import protocol.matter.im;
import protocol.matter.pase;
import protocol.matter.tlv;

nothrow @nogc:


struct TestDevice
{
nothrow @nogc:
    enum passcode = 20202021;

    Channel channel;
    MonoTime now;

    // what reached the channel's owner
    ubyte[max_packet] received;
    size_t received_length;
    uint delivered;
    ubyte opcode;
    bool unsolicited;

    // what the device last got, and what it answers with
    ubyte[max_packet] request;
    size_t request_length;
    ubyte request_opcode, request_flags;
    uint request_counter, request_ack;
    uint packets, acks;
    uint drop;                      // lose this many of the channel's packets
    bool ask_again;                 // make another request from the message handler

    // the device's session
    ushort session, peer_session;
    ulong node, peer_node;
    ushort exchange;
    ubyte[16] rx_key, tx_key;
    uint counter = 5000;
    InetAddress address;

    void start()
    {
        now = MonoTime(1_000_000);
        channel.on_send = &from_channel;
        channel.on_message = &on_message;
        assert(channel.open());
    }

    void on_message(ref Message message)
    {
        ++delivered;
        opcode = message.opcode;
        unsolicited = message.unsolicited;
        received[0 .. message.payload.length] = message.payload[];
        received_length = message.payload.length;
        if (ask_again)
        {
            ask_again = false;
            channel.send(Protocol.interaction, IMOpcode.invoke, 3, now);
        }
    }

    const(ubyte)[] last() const
        => received[0 .. received_length];

    bool from_channel(ref const InetAddress, const(ubyte)[] packet)
    {
        ++packets;
        if (drop)
        {
            --drop;
            return true;
        }
        const size_t header = session ? 8 : 16;
        assert(packet[0] == (session ? 0 : 4) && (packet[1] | packet[2] << 8) == session);
        const uint used = packet[4] | packet[5] << 8 | packet[6] << 16 | packet[7] << 24;
        ubyte[max_packet] plain = void;
        plain[0 .. packet.length] = packet[];
        size_t length = packet.length;
        if (session)
        {
            const ubyte[13] nonce = nonce(used, peer_node);
            assert(aes_ccm(rx_key, nonce, plain[0 .. length], header, 16, true));
            length -= 16;
        }
        else
        {
            peer_node = 0;
            foreach_reverse (b; packet[8 .. 16])
                peer_node = peer_node << 8 | b;
        }
        const(ubyte)[] x = plain[header .. length];
        const size_t at = x[0] & 2 ? 10 : 6;
        if (x[0] & 2)
            request_ack = x[6] | x[7] << 8 | x[8] << 16 | x[9] << 24;
        if (x[1] == SecureOpcode.ack && !x[4])
        {
            ++acks;
            return true;
        }
        request_flags = x[0];
        request_opcode = x[1];
        exchange = cast(ushort)(x[2] | x[3] << 8);
        request_counter = used;
        request[0 .. x.length - at] = x[at .. $];
        request_length = x.length - at;
        return true;
    }

    static ubyte[13] nonce(uint counter, ulong node)
    {
        ubyte[13] r = 0;
        foreach (i; 0 .. 4)
            r[1 + i] = cast(ubyte)(counter >> i * 8);
        foreach (i; 0 .. 8)
            r[5 + i] = cast(ubyte)(node >> i * 8);
        return r;
    }

    enum : ubyte
    {
        opens = 1,
        acks_request = 2,
        reliable = 4,
    }

    void answer(ushort protocol, ubyte opcode, const(ubyte)[] payload, ubyte flags = acks_request | reliable)
    {
        ++counter;
        repeat(protocol, opcode, payload, flags);
    }

    void repeat(ushort protocol, ubyte opcode, const(ubyte)[] payload, ubyte flags = acks_request | reliable)
    {
        ubyte[max_packet] packet = 0;
        size_t n = 8;
        packet[0] = session ? 0 : 1;
        packet[1] = cast(ubyte)peer_session;
        packet[2] = peer_session >> 8;
        foreach (i; 0 .. 4)
            packet[4 + i] = cast(ubyte)(counter >> i * 8);
        if (!session)
        {
            foreach (i; 0 .. 8)
                packet[n++] = cast(ubyte)(peer_node >> i * 8);
        }
        const size_t header = n;
        packet[n++] = flags;
        packet[n++] = opcode;
        packet[n++] = cast(ubyte)exchange;
        packet[n++] = exchange >> 8;
        packet[n++] = cast(ubyte)protocol;
        packet[n++] = 0;
        if (flags & acks_request)
        {
            foreach (i; 0 .. 4)
                packet[n++] = cast(ubyte)(request_counter >> i * 8);
        }
        packet[n .. n + payload.length] = payload[];
        n += payload.length;
        if (session)
        {
            n += 16;
            const ubyte[13] nonce = nonce(counter, node);
            assert(aes_ccm(tx_key, nonce, packet[0 .. n], header, 16, false));
        }
        assert(valid_packet(packet[0 .. n]) && channel.matches(packet[0 .. n]));
        channel.receive(packet[0 .. n], address, now);
    }

    void use_keys(ref const SessionKeys keys, ushort local, ushort peer, ulong local_node, ulong remote_node)
    {
        rx_key = keys[0 .. 16];
        tx_key = keys[16 .. 32];
        session = local;
        peer_session = peer;
        node = local_node;
        peer_node = remote_node;
    }
}


unittest
{
    // pair, with the device's side built on the SPAKE2+ verifier
    TestDevice d;
    d.start();
    Pase pase;
    d.channel.send(Protocol.secure_channel, SecureOpcode.pbkdf_request, pase.request(0x1111, d.channel.payload), d.now);
    assert(d.channel.busy && d.request_opcode == SecureOpcode.pbkdf_request && d.request_flags == 5);
    const ushort exchange = d.exchange;

    SHA256Context context;
    sha_init(context);
    sha_update(context, "CHIP PAKE V1 Commissioning");
    sha_update(context, d.request[0 .. d.request_length]);
    TLVReader r = tlv_message(d.request[0 .. d.request_length]);
    assert(r.next() && r.tag == 1 && r.bytes.length == 32);
    ubyte[256] response = void;
    TLVWriter w = TLVWriter(response);
    w.structure();
    w.bytes(1, r.bytes);
    static immutable ubyte[32] device_random = 7;
    w.bytes(2, device_random);
    w.unsigned(3, 0x2222);
    w.structure(4);
    w.unsigned(1, 1000);
    w.bytes(2, cast(const(ubyte)[])"SPAKE2P Key Salt");
    w.end();
    assert(r.next() && r.tag == 2 && r.value == 0x1111);
    w.end();
    sha_update(context, response[0 .. w.length]);
    d.answer(Protocol.secure_channel, SecureOpcode.pbkdf_response, response[0 .. w.length]);
    assert(d.delivered == 1 && !d.channel.busy && d.acks == 1, "the answer is acknowledged when nothing follows it");

    ubyte[256] output = void;
    SessionKeys ours = void, theirs = void;
    assert(!pase.parameters(d.last[0 .. $ - 1], TestDevice.passcode));
    Pase other = pase;
    ++other._random[0];
    assert(!other.parameters(d.last, TestDevice.passcode), "an answer to somebody else is refused");

    assert(pase.parameters(d.last, TestDevice.passcode) && pase.peer_session == 0x2222);
    d.received[] = 0xEE;
    uint slices = 1;
    while (!pase.derive(1000))
        ++slices;
    assert(slices == 3);
    const size_t pake1 = pase.pake1(output);
    assert(pake1 && !pase.keys(ours), "there are no keys before the device has proved the passcode");
    d.channel.send(Protocol.secure_channel, SecureOpcode.pake1, pake1, d.now);
    assert(d.request_opcode == SecureOpcode.pake1 && d.exchange == exchange, "a late answer stays on the exchange");
    assert(d.request_flags == 7 && d.request_ack == d.counter, "and acknowledges again, because the first may be lost");
    r = tlv_message(output[0 .. pake1]);
    assert(r.next() && r.bytes.length == 65);
    immutable ubyte[4] password = [0x25, 0x42, 0x34, 0x01];
    ubyte[80] hash = void;
    assert(pbkdf2_hmac_sha256(password, cast(const(ubyte)[])"SPAKE2P Key Salt", 1000, hash));
    Spake2pVerifier verifier;
    spake2p_verifier(hash, verifier);
    Spake2p spake;
    ubyte[32] digest = sha_finalise(context);
    assert(spake.begin_verifier(verifier, digest) && spake.finish(r.bytes[0 .. 65]));
    w = TLVWriter(response);
    w.structure();
    w.bytes(1, spake.share);
    w.bytes(2, spake.confirm);
    w.end();
    const size_t pake3 = pase.pake3(response[0 .. w.length], output);
    assert(pake3);
    r = tlv_message(output[0 .. pake3]);
    assert(r.next() && spake.verify(r.bytes[0 .. 32]));
    assert(pase.keys(ours));
    hkdf_sha256(null, spake.key, "SessionKeys", theirs);
    assert(ours == theirs);

    // neither side has a node identifier on this session
    d.channel.secure(ours, 0x1111, 0x2222, 0, 0);
    d.use_keys(theirs, 0x2222, 0x1111, 0, 0);
    d.channel.send(Protocol.interaction, IMOpcode.invoke, 3, d.now);
    d.answer(Protocol.interaction, IMOpcode.invoke_response, null);
    assert(d.delivered == 2 && !d.channel.busy);
}

unittest
{
    // a session between two nodes of a fabric, with the device's side written from the specification
    Fabric fabric;
    fabric.derive("an example secret for testing");
    assert(fabric.id != fabric.node);
    ubyte[32] device_key = 0x31, session_key = 0x32;
    P256Point device_public = void, session_public = void;
    assert(p256_public_key(device_key, device_public) && p256_public_key(session_key, session_public));
    enum ulong device = 0x4142434445464748;
    ubyte[max_certificate] certificate_buffer = void;
    const(ubyte)[] certificate = fabric.node_certificate(device, device_public, certificate_buffer);

    TestDevice d;
    d.start();
    Case case_;
    d.channel.send(Protocol.secure_channel, SecureOpcode.sigma1, case_.sigma1(fabric, device, 0x1111, d.channel.payload), d.now);
    const(ubyte)[] sigma1 = d.request[0 .. d.request_length];
    TLVReader r = tlv_message(sigma1);
    assert(r.next() && r.next() && r.next() && r.tag == 3);
    assert(r.next() && r.tag == 4);
    P256Point controller_public = r.bytes[0 .. 65];
    ubyte[32] shared_secret = void;
    assert(p256_ecdh(session_key, controller_public, shared_secret));

    ubyte[145] salt = void;
    static immutable ubyte[32] random = 9;
    salt[0 .. 16] = fabric.identity_key;
    salt[16 .. 48] = random;
    salt[48 .. 113] = session_public;
    salt[113 .. 145] = sha256(sigma1);
    ubyte[16] key = void;
    hkdf_sha256(salt, shared_secret, "Sigma2", key);

    size_t make_sigma2(ubyte[] output, const(ubyte)[] certificate, ref const ubyte[32] signer)
    {
        ubyte[64] signature = void;
        const ubyte[32] hash = signed_hash(certificate, session_public, controller_public);
        assert(ecdsa_p256_sign(signer, hash, signature));
        ubyte[512] sealed = void;
        TLVWriter w = TLVWriter(sealed);
        w.structure();
        w.bytes(1, certificate);
        w.bytes(3, signature);
        w.bytes(4, random[0 .. 16]);
        w.end();
        const size_t length = w.length + 16;
        assert(aes_ccm(key, sigma2_nonce, sealed[0 .. length], 0, 16, false));
        w = TLVWriter(output);
        w.structure();
        w.bytes(1, random);
        w.unsigned(2, 0x2222);
        w.bytes(3, session_public);
        w.bytes(4, sealed[0 .. length]);
        w.end();
        assert(!w.failed);
        return w.length;
    }

    ubyte[1024] sigma2 = void, scratch = void, output = void;
    size_t length = make_sigma2(sigma2, certificate, device_key);

    // a certificate for another node, one that is not ours, and a device without the certificate's key are refused
    bool refused(const(ubyte)[] certificate, ref const ubyte[32] signer, ulong expected)
    {
        Case attempt = case_;
        const size_t n = make_sigma2(scratch, certificate, signer);
        return attempt.sigma3(fabric, expected, scratch[0 .. n], output) == 0;
    }
    assert(!refused(certificate, device_key, device));
    assert(refused(certificate, device_key, device + 1));
    assert(refused(certificate, session_key, device));
    Fabric stranger;
    stranger.derive("somebody else's secret");
    ubyte[max_certificate] strange_buffer = void;
    assert(refused(stranger.node_certificate(device, device_public, strange_buffer), device_key, device));
    strange_buffer[0 .. certificate.length] = certificate[];
    strange_buffer[certificate.length - 5] ^= 1;
    assert(refused(strange_buffer[0 .. certificate.length], device_key, device));

    SHA256Context transcript;
    sha_init(transcript);
    sha_update(transcript, sigma1);
    sha_update(transcript, sigma2[0 .. length]);
    const size_t sigma3 = case_.sigma3(fabric, device, sigma2[0 .. length], output);
    assert(sigma3 && case_.peer_session == 0x2222);

    // the device checks our certificate and signature
    SHA256Context t = transcript;
    salt[16 .. 48] = sha_finalise(t);
    hkdf_sha256(salt[0 .. 48], shared_secret, "Sigma3", key);
    r = tlv_message(output[0 .. sigma3]);
    assert(r.next() && r.tag == 1);
    scratch[0 .. r.bytes.length] = r.bytes[];
    assert(aes_ccm(key, sigma3_nonce, scratch[0 .. r.bytes.length], 0, 16, true));
    r = tlv_message(scratch[0 .. r.bytes.length - 16]);
    assert(r.next() && r.tag == 1);
    ubyte[max_certificate] ours_buffer = void;
    assert(r.bytes == fabric.our_certificate(ours_buffer));
    const ubyte[32] hash = signed_hash(r.bytes, controller_public, session_public);
    P256Point our_public = void;
    assert(p256_public_key(fabric.key, our_public));
    assert(r.next() && r.tag == 3 && ecdsa_p256_verify(our_public, hash, r.bytes[0 .. 64]));

    sha_update(transcript, output[0 .. sigma3]);
    salt[16 .. 48] = sha_finalise(transcript);
    SessionKeys ours = void, theirs = void;
    hkdf_sha256(salt[0 .. 48], shared_secret, "SessionKeys", theirs);
    case_.keys(fabric, ours);
    assert(ours == theirs);
}

unittest
{
    // the session's own work: encryption, repeats, acknowledgements and reports
    TestDevice d;
    d.start();
    SessionKeys keys = void;
    foreach (i, ref k; keys)
        k = cast(ubyte)i;
    d.channel.secure(keys, 0x1111, 0x2222, 77, 88);
    d.use_keys(keys, 0x2222, 0x1111, 88, 77);

    static immutable ubyte[3] question = [1, 2, 3];
    static immutable ubyte[2] reply = [4, 5];
    d.channel.payload[0 .. 3] = question;
    d.drop = 2;
    d.channel.send(Protocol.interaction, IMOpcode.read, 3, d.now);
    assert(d.packets == 1 && !d.request_length);
    MonoTime when;
    foreach (i; 0 .. 2)
    {
        assert(d.channel.next_deadline(when) && when >= d.now + 550.msecs);
        assert(d.channel.tick(when - 1.msecs) && d.packets == i + 1);
        d.now = when;
        assert(d.channel.tick(d.now));
    }
    assert(d.packets == 3 && d.request[0 .. d.request_length] == question, "it is repeated until it arrives");

    // acknowledged first, answered later
    d.answer(Protocol.secure_channel, SecureOpcode.ack, null, TestDevice.acks_request);
    assert(!d.delivered && d.channel.busy);
    assert(d.channel.next_deadline(when) && when > d.now + 20.seconds);
    d.answer(Protocol.interaction, IMOpcode.report, reply);
    assert(d.delivered == 1 && d.last == reply && !d.unsolicited && !d.channel.busy);
    assert(d.acks == 1 && d.request_ack == d.counter);
    d.repeat(Protocol.interaction, IMOpcode.report, reply);
    assert(d.delivered == 1 && d.acks == 2, "a repeat is acknowledged and not delivered");

    // another request has an exchange of its own
    d.channel.send(Protocol.interaction, IMOpcode.invoke, 3, d.now);
    const ushort first = d.exchange;
    d.ask_again = true;
    d.answer(Protocol.interaction, IMOpcode.invoke_response, reply);
    assert(d.delivered == 2 && d.acks == 3 && d.request_ack == d.counter);
    assert(d.exchange == cast(ushort)(first + 1) && d.request_flags == 5 && d.channel.busy);
    d.answer(Protocol.interaction, IMOpcode.invoke_response, reply);
    assert(d.delivered == 3 && d.acks == 4 && !d.channel.busy);
    d.delivered = 1;
    d.acks = 2;

    // an unsolicited report is answered with a status each time it arrives, and delivered once
    static immutable ubyte[6] report = [0x15, 0x36, 0x01, 0x18, 0x18, 0x00];
    d.exchange = 0x4321;
    d.answer(Protocol.interaction, IMOpcode.report, report[0 .. 5], TestDevice.opens | TestDevice.reliable);
    assert(d.delivered == 2 && d.unsolicited && d.acks == 2);
    assert(d.request_opcode == IMOpcode.status && d.exchange == 0x4321 && d.request_flags == 2 && d.request_ack == d.counter);
    assert(read_status(d.request[0 .. d.request_length]) == 0);
    d.request_opcode = 0;
    d.repeat(Protocol.interaction, IMOpcode.report, report[0 .. 5], TestDevice.opens | TestDevice.reliable);
    assert(d.delivered == 2 && d.request_opcode == IMOpcode.status);
    static immutable ubyte[4] quiet = [0x15, 0x29, 0x04, 0x18];
    d.answer(Protocol.interaction, IMOpcode.report, quiet, TestDevice.opens | TestDevice.reliable);
    assert(d.delivered == 3 && d.acks == 3, "one that wants no status is only acknowledged");

    // counters may arrive out of order, but not twice
    const uint latest = d.counter;
    foreach (behind; [3u, 1u, 32u])
    {
        const uint before = d.delivered;
        d.counter = latest + 40 - behind;
        if (behind == 3)
        {
            d.counter = latest + 40;
            d.repeat(Protocol.interaction, IMOpcode.report, quiet, TestDevice.opens);
            assert(d.delivered == before + 1);
            d.counter = latest + 37;
        }
        const uint expected = d.delivered + 1;
        d.repeat(Protocol.interaction, IMOpcode.report, quiet, TestDevice.opens);
        d.repeat(Protocol.interaction, IMOpcode.report, quiet, TestDevice.opens);
        assert(d.delivered == expected);
    }
    d.counter = latest + 40 - 33;
    const uint before = d.delivered;
    d.repeat(Protocol.interaction, IMOpcode.report, quiet, TestDevice.opens);
    assert(d.delivered == before, "too old to tell");
    d.counter = latest + 100;

    // a forged packet changes nothing, and does not use up its counter
    d.address = InetAddress(IPv6Addr.loopback, 1);
    d.tx_key[0] ^= 1;
    d.answer(Protocol.interaction, IMOpcode.report, quiet, TestDevice.opens);
    assert(d.delivered == before && d.channel.peer != d.address);
    d.tx_key[0] ^= 1;
    d.repeat(Protocol.interaction, IMOpcode.report, quiet, TestDevice.opens);
    assert(d.delivered == before + 1);

    // we follow the device to a new address, but not back when an older packet or a repeat comes late
    const InetAddress moved = d.address;
    assert(d.channel.peer == moved);
    d.address = InetAddress(IPv6Addr.loopback, 2);
    d.repeat(Protocol.interaction, IMOpcode.report, quiet, TestDevice.opens);
    d.counter -= 3;
    d.repeat(Protocol.interaction, IMOpcode.report, quiet, TestDevice.opens);
    assert(d.delivered == before + 2 && d.channel.peer == moved);
    d.counter += 3;

    // nobody there
    d.drop = uint.max;
    const uint sent = d.packets;
    d.channel.send(Protocol.interaction, IMOpcode.read, 3, d.now);
    const MonoTime begun = d.now;
    while (d.channel.tick(d.now))
        assert(d.channel.next_deadline(d.now));
    assert(d.packets == sent + 5 && d.now - begun < 10.seconds);
    d.channel.close();
    assert(!d.channel.busy && !d.channel.next_deadline(when));

    // a request that is made after the session closed must not go out in the clear
    d.drop = 0;
    const uint before_closing = d.packets;
    d.channel.send(Protocol.interaction, IMOpcode.invoke, 3, d.now);
    assert(d.packets == before_closing && !d.channel.busy);
}

unittest
{
    // over a transport that loses nothing, there are no repeats and no acknowledgements
    TestDevice d;
    d.start();
    assert(d.channel.open(true));
    d.channel.send(Protocol.secure_channel, SecureOpcode.pbkdf_request, 3, d.now);
    assert(d.request_flags == TestDevice.opens);
    MonoTime when;
    assert(d.channel.next_deadline(when) && when == d.now + channel_response_timeout);
    d.now += 20.seconds;
    assert(d.channel.tick(d.now) && d.packets == 1);
    // a device that asks for an acknowledgement all the same does not get one
    d.answer(Protocol.secure_channel, SecureOpcode.pbkdf_response, null, TestDevice.reliable);
    assert(d.delivered == 1 && d.packets == 1 && !d.channel.busy);
    d.channel.send(Protocol.secure_channel, SecureOpcode.pake1, 3, d.now);
    assert(d.request_flags == TestDevice.opens && d.packets == 2);
    assert(!d.channel.tick(d.now + channel_response_timeout));
    // and a network is a network again
    assert(d.channel.open());
    d.channel.send(Protocol.secure_channel, SecureOpcode.sigma1, 3, d.now);
    assert(d.request_flags == (TestDevice.opens | TestDevice.reliable));
}
