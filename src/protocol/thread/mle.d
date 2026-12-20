module protocol.thread.mle;

import urt.crypto.aes_ccm;
import urt.digest.hmac;
import urt.digest.sha;

nothrow @nogc:


enum ushort mle_port = 19788;
enum size_t mle_aux_length = 10;
enum size_t mle_mic_length = 4;
enum size_t mle_overhead = 1 + mle_aux_length + mle_mic_length;

enum MleCommand : ubyte
{
    link_request,
    link_accept,
    link_accept_and_request,
    link_reject,
    advertisement,
    update,
    update_request,
    data_request,
    data_response,
    parent_request,
    parent_response,
    child_id_request,
    child_id_response,
    child_update_request,
    child_update_response,
    announce,
    discovery_request,
    discovery_response,
}

enum MleTlv : ubyte
{
    source_address,
    mode,
    timeout,
    challenge,
    response,
    link_frame_counter,
    link_quality,
    network_parameter,
    mle_frame_counter,
    route64,
    address16,
    leader_data,
    network_data,
    tlv_request,
    scan_mask,
    connectivity,
    link_margin,
    status,
    version_,
    address_registration,
    channel,
    pan_id,
    active_timestamp,
    pending_timestamp,
    active_dataset,
    pending_dataset,
}

enum MleMode : ubyte
{
    full_network_data = 1 << 0,
    full_device = 1 << 1,
    secure_data_requests = 1 << 2,
    rx_on_when_idle = 1 << 3,
}

// the MLE key and the MAC key of one key sequence (Thread 1.1, 7.1.4)
void thread_derive_keys(ref const ubyte[16] network_key, uint sequence, ref ubyte[16] mle_key, ref ubyte[16] mac_key)
{
    ubyte[10] message = [cast(ubyte)(sequence >> 24), cast(ubyte)(sequence >> 16), cast(ubyte)(sequence >> 8), cast(ubyte)sequence,
                         'T', 'h', 'r', 'e', 'a', 'd'];
    ubyte[32] keys = hmac!SHA256Context(network_key[], message[]);
    mle_key = keys[0 .. 16];
    mac_key = keys[16 .. 32];
}

ubyte thread_key_index(uint sequence) pure
    => cast(ubyte)((sequence & 0x7F) + 1);

struct MleBuilder
{
nothrow @nogc:
    ubyte[] buffer;
    size_t length;

    this(ubyte[] buffer, MleCommand command) pure
    {
        this.buffer = buffer;
        buffer[0] = command;
        length = 1;
    }

    void put(MleTlv type, scope const(ubyte)[] value...) pure
    {
        assert(value.length < 0xFF, "TODO: extended TLV lengths");
        buffer[length] = type;
        buffer[length + 1] = cast(ubyte)value.length;
        buffer[length + 2 .. length + 2 + value.length] = value[];
        length += 2 + value.length;
    }

    void put32(MleTlv type, uint value) pure
    {
        put(type, cast(ubyte)(value >> 24), cast(ubyte)(value >> 16), cast(ubyte)(value >> 8), cast(ubyte)value);
    }

    const(ubyte)[] message() const pure
        => buffer[0 .. length];
}

// null where the TLV is absent or the list is malformed before it
const(ubyte)[] mle_find(const(ubyte)[] tlvs, ubyte type) pure
{
    while (tlvs.length >= 2)
    {
        size_t length = tlvs[1], header = 2;
        if (length == 0xFF)
        {
            if (tlvs.length < 4)
                return null;
            length = (tlvs[2] << 8) | tlvs[3];
            header = 4;
        }
        if (tlvs.length < header + length)
            return null;
        if (tlvs[0] == type)
            return tlvs[header .. header + length];
        tlvs = tlvs[header + length .. $];
    }
    return null;
}

bool mle_has(const(ubyte)[] tlvs, ubyte type) pure
    => mle_find(tlvs, type).ptr !is null;

// message takes the security suite, the auxiliary header, the sealed body and its MIC
size_t mle_seal(ref const ubyte[16] key, ref const ubyte[8] sender, ref const ubyte[16] source, ref const ubyte[16] destination,
                uint counter, uint sequence, const(ubyte)[] body_, ubyte[] message)
{
    size_t total = mle_overhead + body_.length;
    assert(message.length >= total);
    message[0] = 0;
    message[1] = 0x15;
    message[2] = cast(ubyte)counter;
    message[3] = cast(ubyte)(counter >> 8);
    message[4] = cast(ubyte)(counter >> 16);
    message[5] = cast(ubyte)(counter >> 24);
    message[6] = cast(ubyte)(sequence >> 24);
    message[7] = cast(ubyte)(sequence >> 16);
    message[8] = cast(ubyte)(sequence >> 8);
    message[9] = cast(ubyte)sequence;
    message[10] = thread_key_index(sequence);

    ubyte[32 + mle_aux_length] aad = void;
    aad[0 .. 16] = source[];
    aad[16 .. 32] = destination[];
    aad[32 .. $] = message[1 .. 1 + mle_aux_length];
    ubyte[13] nonce = mle_nonce(sender, counter);
    size_t start = 1 + mle_aux_length;
    if (aes_ccm_encrypt(key[], nonce[], aad[], body_, message[start .. start + body_.length], message[total - mle_mic_length .. total]).failed)
        return 0;
    return total;
}

// the key sequence and frame counter a secured message names, before any key is tried on it
bool mle_peek(const(ubyte)[] message, out uint sequence, out uint counter) pure
{
    if (message.length < mle_overhead + 1 || message[0] != 0 || message[1] != 0x15)
        return false;
    counter = message[2] | (message[3] << 8) | (message[4] << 16) | (message[5] << 24);
    sequence = (message[6] << 24) | (message[7] << 16) | (message[8] << 8) | message[9];
    return message[10] == thread_key_index(sequence);
}

// body_ takes the command and its TLVs; returns their length, 0 where the message does not open
size_t mle_open(ref const ubyte[16] key, ref const ubyte[8] sender, ref const ubyte[16] source, ref const ubyte[16] destination,
                const(ubyte)[] message, ubyte[] body_)
{
    uint sequence, counter;
    if (!mle_peek(message, sequence, counter))
        return 0;
    size_t start = 1 + mle_aux_length, end = message.length - mle_mic_length;
    if (body_.length < end - start)
        return 0;

    ubyte[32 + mle_aux_length] aad = void;
    aad[0 .. 16] = source[];
    aad[16 .. 32] = destination[];
    aad[32 .. $] = message[1 .. start];
    ubyte[13] nonce = mle_nonce(sender, counter);
    if (aes_ccm_decrypt(key[], nonce[], aad[], message[start .. end], message[end .. $], body_[0 .. end - start]).failed)
        return 0;
    return end - start;
}


unittest
{
    // Thread 1.1 specification, 7.1.4.1
    static immutable ubyte[16] network_key = [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF];
    static immutable ubyte[16] mle_0 = [0x54, 0x45, 0xF4, 0x15, 0x8F, 0xD7, 0x59, 0x12, 0x17, 0x58, 0x09, 0xF8, 0xB5, 0x7A, 0x66, 0xA4];
    static immutable ubyte[16] mac_0 = [0xDE, 0x89, 0xC5, 0x3A, 0xF3, 0x82, 0xB4, 0x21, 0xE0, 0xFD, 0xE5, 0xA9, 0xBA, 0xE3, 0xBE, 0xF0];
    ubyte[16] mle_key, mac_key;
    thread_derive_keys(network_key, 0, mle_key, mac_key);
    assert(mle_key == mle_0 && mac_key == mac_0);
    assert(thread_key_index(0) == 1 && thread_key_index(127) == 128 && thread_key_index(128) == 1);

    ubyte[64] tlvs;
    auto b = MleBuilder(tlvs[], MleCommand.parent_request);
    b.put(MleTlv.mode, 0x0D);
    b.put(MleTlv.challenge, 1, 2, 3, 4, 5, 6, 7, 8);
    b.put32(MleTlv.timeout, 240);
    const(ubyte)[] message = b.message;
    assert(message[0] == MleCommand.parent_request && message.length == 1 + 3 + 10 + 6);
    assert(mle_find(message[1 .. $], MleTlv.challenge).length == 8 && mle_find(message[1 .. $], MleTlv.timeout)[3] == 240);
    assert(!mle_has(message[1 .. $], MleTlv.response) && mle_find(message[1 .. $ - 1], MleTlv.timeout) is null);

    static immutable ubyte[8] sender = [0x02, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77];
    ubyte[16] source, destination;
    source[0] = 0xFE;
    source[1] = 0x80;
    destination[0] = 0xFF;
    destination[1] = 0x02;
    destination[15] = 0x02;
    ubyte[96] wire, opened;
    size_t n = mle_seal(mle_key, sender, source, destination, 7, 0, message, wire[]);
    assert(n == message.length + mle_overhead && wire[1] == 0x15 && wire[10] == 1);
    uint sequence, counter;
    assert(mle_peek(wire[0 .. n], sequence, counter) && sequence == 0 && counter == 7);
    assert(mle_open(mle_key, sender, source, destination, wire[0 .. n], opened[]) == message.length);
    assert(opened[0 .. message.length] == message);

    // the addresses it travelled between are part of what the MIC covers
    destination[15] = 0x01;
    assert(mle_open(mle_key, sender, source, destination, wire[0 .. n], opened[]) == 0);
    destination[15] = 0x02;
    assert(mle_open(mac_key, sender, source, destination, wire[0 .. n], opened[]) == 0);
    wire[12] ^= 1;
    assert(mle_open(mle_key, sender, source, destination, wire[0 .. n], opened[]) == 0);
}


private:

ubyte[13] mle_nonce(ref const ubyte[8] sender, uint counter) pure
{
    ubyte[13] nonce = void;
    nonce[0 .. 8] = sender[];
    nonce[8] = cast(ubyte)(counter >> 24);
    nonce[9] = cast(ubyte)(counter >> 16);
    nonce[10] = cast(ubyte)(counter >> 8);
    nonce[11] = cast(ubyte)counter;
    nonce[12] = 5;
    return nonce;
}
