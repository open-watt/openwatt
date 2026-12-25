module protocol.thread.mle;

version (thread):

import urt.crypto.aes_ccm;
import urt.digest.hmac;
import urt.digest.sha;
import urt.endian;

nothrow @nogc:


enum ushort mle_port = 19788;
enum size_t thread_mic_length = 4;

enum MleCommand : ubyte
{
    advertisement = 4,
    parent_request = 9,
    parent_response = 10,
    child_id_request = 11,
    child_id_response = 12,
    child_update_request = 13,
    child_update_response = 14,
}

enum MleTlv : ubyte
{
    source_address = 0,
    mode = 1,
    timeout = 2,
    challenge = 3,
    response = 4,
    link_frame_counter = 5,
    mle_frame_counter = 8,
    route = 9,
    address16 = 10,
    leader_data = 11,
    network_data = 12,
    tlv_request = 13,
    scan_mask = 14,
    connectivity = 15,
    link_margin = 16,
    status = 17,
    version_ = 18,
    address_registration = 19,
    active_timestamp = 22,
    active_dataset = 24,
}

// the TLVs in a dataset
enum DatasetTlv : ubyte
{
    channel = 0,
    pan_id = 1,
    extended_pan_id = 2,
    network_name = 3,
    pskc = 4,
    network_key = 5,
    mesh_local_prefix = 7,
    security_policy = 12,
    active_timestamp = 14,
    channel_mask = 53,
}

// where an MLE message's parts lie in the IPv6 datagram that carries it
enum MleField : ubyte
{
    source = 8,
    destination = 24,
    udp = 40,
    suite = 48,
    control = 49,
    counter = 50,
    sequence = 54,
    key_index = 58,
    command = 59,
    tlvs = 60,
}

enum ubyte mle_control = 0x15;      // ENC-MIC-32, under the key its sequence number names

// one key sequence's MLE key and then its MAC key (Thread 1.1, 7.1.4)
ubyte[32] thread_keys(ref const ubyte[16] network_key, uint sequence)
{
    ubyte[10] message = [0, 0, 0, 0, 'T', 'h', 'r', 'e', 'a', 'd'];
    message[0 .. 4] = sequence.nativeToBigEndian;
    return hmac!SHA256Context(network_key[], message[]);
}

ubyte thread_key_index(uint sequence) pure
    => cast(ubyte)((sequence & 0x7F) + 1);

// seals or opens a message under the nonce that MAC frames and MLE share
bool thread_crypt(ref const ubyte[16] key, ref const ubyte[8] sender, uint counter, ubyte[] message, size_t text, bool open)
{
    ubyte[13] nonce = void;
    nonce[0 .. 8] = sender[];
    nonce[8 .. 12] = counter.nativeToBigEndian;
    nonce[12] = 5;
    return aes_ccm(key, nonce, message, text, thread_mic_length, open);
}

// Seals or opens the MLE message in a datagram whose headers are complete, but for the UDP checksum.
bool mle_crypt(ref const ubyte[16] key, ref const ubyte[8] sender, ubyte[] datagram, bool open)
{
    // the MIC covers both addresses and the security header: they stand together ahead of the text while it is computed
    enum size_t from = MleField.control - 32;
    ubyte[MleField.control] headers = datagram[0 .. MleField.control];
    datagram[from .. MleField.control] = headers[MleField.source .. MleField.udp];
    uint counter = datagram[MleField.counter .. MleField.sequence][0 .. 4].littleEndianToNative!uint;
    bool ok = thread_crypt(key, sender, counter, datagram[from .. $], MleField.command - from, open);
    datagram[0 .. MleField.control] = headers[];
    return ok;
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
            length = tlvs[2 .. 4][0 .. 2].bigEndianToNative!ushort;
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


unittest
{
    // Thread 1.1 specification, 7.1.4.1
    static immutable ubyte[16] network_key = [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF];
    static immutable ubyte[32] expected = [0x54, 0x45, 0xF4, 0x15, 0x8F, 0xD7, 0x59, 0x12, 0x17, 0x58, 0x09, 0xF8, 0xB5, 0x7A, 0x66, 0xA4,
                                           0xDE, 0x89, 0xC5, 0x3A, 0xF3, 0x82, 0xB4, 0x21, 0xE0, 0xFD, 0xE5, 0xA9, 0xBA, 0xE3, 0xBE, 0xF0];
    ubyte[32] keys = thread_keys(network_key, 0);
    assert(keys == expected);
    assert(thread_key_index(0) == 1 && thread_key_index(127) == 128 && thread_key_index(128) == 1);

    // both addresses, the security header and the text are covered, and the headers come back as they were
    static immutable ubyte[8] sender = [0x02, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77];
    ubyte[80] datagram, original;
    foreach (i, ref b; original)
        b = cast(ubyte)(i * 3);
    datagram = original;
    assert(mle_crypt(keys[0 .. 16], sender, datagram, false));
    assert(datagram[0 .. MleField.command] == original[0 .. MleField.command] && datagram[MleField.command .. 76] != original[MleField.command .. 76]);
    ubyte[80] sealed = datagram;
    assert(mle_crypt(keys[0 .. 16], sender, datagram, true) && datagram[0 .. 76] == original[0 .. 76]);
    static immutable ubyte[5] covered = [MleField.source, MleField.udp - 1, MleField.sequence, MleField.command, 79];
    foreach (at; covered)
    {
        datagram = sealed;
        datagram[at] ^= 1;
        assert(!mle_crypt(keys[0 .. 16], sender, datagram, true));
    }

    static immutable ubyte[9] tlvs = [MleTlv.mode, 1, 0x0D, MleTlv.active_dataset, 0xFF, 0, 1, 7, MleTlv.status];
    assert(mle_find(tlvs[], MleTlv.mode) == tlvs[2 .. 3] && mle_find(tlvs[], MleTlv.active_dataset) == tlvs[7 .. 8]);
    assert(!mle_find(tlvs[], MleTlv.status) && !mle_find(tlvs[0 .. 7], MleTlv.active_dataset));
}
