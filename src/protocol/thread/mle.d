module protocol.thread.mle;

version (thread):

import urt.crypto.aes_ccm;
import urt.digest.hmac;
import urt.digest.sha;
import urt.endian;

import router.iface.sixlowpan : LowpanContexts;
import router.iface.wpan : wpan_no_short_address;

nothrow @nogc:


enum ushort mle_port = 19788;
enum size_t thread_mic_length = 4;

enum MleCommand : ubyte
{
    advertisement = 4,
    data_request = 7,
    data_response = 8,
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

// The /64 that the devices of a network take addresses in, to be reached from beyond it: the same each time for one
// network, without anything stored.
ubyte[8] thread_routable_prefix(ref const ubyte[16] network_key)
{
    static immutable ubyte[8] purpose = ['r', 'o', 'u', 't', 'a', 'b', 'l', 'e'];
    ubyte[32] digest = hmac!SHA256Context(network_key[], purpose[]);
    ubyte[8] prefix = digest[0 .. 8];
    prefix[0] = 0xFD;
    return prefix;
}

// What a device's addresses end in on this network. It stays the same over a restart, so a device can tell what it left behind.
ubyte[8] thread_mesh_iid(ref const ubyte[16] network_key, ulong device)
{
    ubyte[8] message = device.nativeToBigEndian;
    ubyte[32] digest = hmac!SHA256Context(network_key[], message[]);
    return digest[0 .. 8];
}

// Network data (Thread 1.1, 5.18) tells the devices of a network of the way out of it: a prefix to take addresses in,
// what number stands for it in compressed headers, and the router to it, and to all else where that is a gateway.
ubyte[22] thread_network_data(ref const ubyte[8] prefix, ubyte context, ushort rloc16, bool gateway) pure
{
    ubyte[22] data = [NetworkDataTlv.prefix << 1 | 1, 20, 0, 64, 0, 0, 0, 0, 0, 0, 0, 0,
                      NetworkDataTlv.border_router << 1 | 1, 4, 0, 0, BorderRouter.slaac | BorderRouter.preferred | BorderRouter.on_mesh, 0,
                      NetworkDataTlv.context << 1 | 1, 2, 0x10, 64];
    data[4 .. 12] = prefix;
    data[14 .. 16] = rloc16.nativeToBigEndian;
    if (gateway)
        data[16] |= BorderRouter.gateway;
    data[20] |= context;
    return data;
}

// where devices register their services
ubyte[27] thread_srp_service(ushort rloc16, ref const ubyte[16] address, ushort port) pure
{
    ubyte[27] data = [NetworkDataTlv.service << 1 | 1, 25, 0x80, srp_service[0], srp_service[1], NetworkDataTlv.server << 1 | 1, 20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    data[7 .. 9] = rloc16.nativeToBigEndian;
    data[9 .. 25] = address;
    data[25 .. 27] = port.nativeToBigEndian;
    return data;
}

// what network data says of the ways out of the network
struct NetworkWays
{
    const(ubyte)[] prefix;      // to take an address in, the least where there are more, or null
    bool gateway;
    ubyte flags;                // of the entry for the device that asks, or none
    ushort srp_port;            // where that device takes registrations, or 0
    ushort former = wpan_no_short_address;  // where it took them before a restart
}

NetworkWays thread_read_network_data(const(ubyte)[] data, ushort rloc16, ref const ubyte[8] mesh_iid, ref LowpanContexts contexts) pure
{
    NetworkWays ways;
    while (data.length >= 2 && data.length - 2 >= data[1])
    {
        const(ubyte)[] prefix = data[2 .. 2 + data[1]], about;
        uint kind = data[0] >> 1;
        data = data[2 + prefix.length .. $];
        if (kind == NetworkDataTlv.prefix && prefix.length >= 10 && prefix[1] == 64)
        {
            about = prefix[10 .. $];
            prefix = prefix[2 .. 10];
        }
        else if (kind == NetworkDataTlv.service && prefix.length >= 3 && prefix[0] & 0x80 && prefix[1 .. 3] == srp_service[])
            about = prefix[3 .. $];
        while (about.length >= 2 && about.length - 2 >= about[1])
        {
            const(ubyte)[] value = about[2 .. 2 + about[1]];
            uint type = about[0] >> 1;
            about = about[2 + value.length .. $];
            if (type == NetworkDataTlv.server)
            {
                if (value.length != 20)
                    continue;
                if (value[0 .. 2] == rloc16.nativeToBigEndian)
                    ways.srp_port = value[18 .. 20].bigEndianToNative!ushort;
                else if (value[10 .. 18] == mesh_iid)
                    ways.former = value[0 .. 2].bigEndianToNative!ushort;
            }
            else if (type == NetworkDataTlv.border_router)
            {
                for (; value.length >= 4; value = value[4 .. $])
                {
                    if (value[0 .. 2] == rloc16.nativeToBigEndian)
                        ways.flags = value[2];
                    if (value[2] & BorderRouter.gateway)
                        ways.gateway = true;
                    if (value[2] & BorderRouter.slaac && value[2] & BorderRouter.on_mesh &&
                        (!ways.prefix || prefix[0 .. 8].bigEndianToNative!ulong < ways.prefix[0 .. 8].bigEndianToNative!ulong))
                        ways.prefix = prefix;
                }
            }
            else if (type == NetworkDataTlv.context && value.length >= 1)
            {
                contexts.prefix[value[0] & 15] = prefix[0 .. 8];
                contexts.valid |= 1 << (value[0] & 15);
            }
        }
    }
    return ways;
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


private:

enum NetworkDataTlv : ubyte
{
    prefix = 1,
    border_router = 2,
    context = 3,
    service = 5,
    server = 6,
}

static immutable ubyte[2] srp_service = [1, 0x5D];      // its length and number

enum BorderRouter : ubyte
{
    preferred = 0x20,
    slaac = 0x10,
    gateway = 0x02,     // a way to anywhere, not to the prefix alone
    on_mesh = 0x01,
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

    // network data comes back as it was made, whatever goes ahead of it, and none is read past a cut
    static immutable ubyte[8] prefix = [0xFD, 1, 2, 3, 4, 5, 6, 7];
    static immutable ubyte[16] server = [0xFD, 9, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8];
    ubyte[49] data = void;
    data[0 .. 27] = thread_srp_service(0x2C00, server, 53535);
    data[27 .. 49] = thread_network_data(prefix, 1, 0x2C00, true);
    foreach (length; 0 .. data.length + 1)
    {
        LowpanContexts contexts;
        NetworkWays ways = thread_read_network_data(data[0 .. length], 0x2C00, server[8 .. 16], contexts);
        bool whole = length == data.length;
        assert((ways.prefix == prefix[]) == whole && ways.gateway == whole && contexts.valid == (whole ? 2 : 0));
        assert(ways.srp_port == (length >= 27 ? 53535 : 0) && ways.flags == (whole ? data[27 + 16] : 0));
        assert(!whole || contexts.prefix[1] == prefix);
        assert(ways.former == wpan_no_short_address);
        ways = thread_read_network_data(data[0 .. length], 0x2C01, server[8 .. 16], contexts);
        assert(ways.former == (length >= 27 ? 0x2C00 : wpan_no_short_address) && !ways.srp_port);
    }

    // several devices can be the way to one prefix
    static immutable ubyte[22] shared_ = [NetworkDataTlv.prefix << 1 | 1, 20, 0, 64, 0xFD, 1, 2, 3, 4, 5, 6, 7,
                                          NetworkDataTlv.border_router << 1 | 1, 8, 0x2C, 0x01, 0x31, 0, 0x04, 0x00, 0x33, 0];
    LowpanContexts none;
    assert(thread_read_network_data(shared_[], 0x0400, server[8 .. 16], none) == NetworkWays(prefix[], true, 0x33));
    assert(thread_read_network_data(shared_[], 0x2C01, server[8 .. 16], none).flags == 0x31 && thread_read_network_data(shared_[], 0x2C00, server[8 .. 16], none).flags == 0);

    static immutable ubyte[9] tlvs = [MleTlv.mode, 1, 0x0D, MleTlv.active_dataset, 0xFF, 0, 1, 7, MleTlv.status];
    assert(mle_find(tlvs[], MleTlv.mode) == tlvs[2 .. 3] && mle_find(tlvs[], MleTlv.active_dataset) == tlvs[7 .. 8]);
    assert(!mle_find(tlvs[], MleTlv.status) && !mle_find(tlvs[0 .. 7], MleTlv.active_dataset));
}
