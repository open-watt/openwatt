module protocol.tesla.vehicle_codec;

import urt.array;
import urt.crypto.aes : aes_gcm_decrypt;
import urt.digest.sha;
import urt.encoding : hex_decode;
import urt.result;
import urt.uuid;

import manager.features : has;

import protocol.tesla.vehicle_crypto;
import protocol.tesla.vehicle_retry : VehicleCommandKind;

import tools.protobuf;

static assert(has!"tesla_vehicle", "Tesla vehicle BLE requires an AES-GCM/ECDH P-256 crypto backend");

nothrow @nogc:

mixin LoadProtobuf!"protocol/tesla/commands.proto";
version (unittest) mixin LoadProtobuf!"protocol/tesla/messages.proto";

enum GUID TESLA_SERVICE_UUID = GUID(0x00000211, 0xb2d1, 0x43f0, [0x9b, 0x88, 0x96, 0x0c, 0xeb, 0xf8, 0xb9, 0x1e]);
enum GUID TESLA_TX_CHAR_UUID = GUID(0x00000212, 0xb2d1, 0x43f0, [0x9b, 0x88, 0x96, 0x0c, 0xeb, 0xf8, 0xb9, 0x1e]);
enum GUID TESLA_RX_CHAR_UUID = GUID(0x00000213, 0xb2d1, 0x43f0, [0x9b, 0x88, 0x96, 0x0c, 0xeb, 0xf8, 0xb9, 0x1e]);

// BLE advertisement local name format: 'S' + 16 hex chars + 'C'
// where the 16 hex chars are the lowercase hex of SHA1(VIN)[:8].
enum size_t TESLA_LOCAL_NAME_LEN = 18;

void tesla_vin_hash(const(char)[] vin, out ubyte[8] hash)
{
    SHA1Context ctx;
    sha_init(ctx);
    sha_update(ctx, cast(const(ubyte)[])vin);
    Array!ubyte digest = sha_finalise(ctx);
    hash[] = digest[0 .. 8];
}

bool parse_tesla_local_name(const(char)[] local_name, out ubyte[8] hash) pure
{
    if (local_name.length != TESLA_LOCAL_NAME_LEN)
        return false;
    if (local_name[0] != 'S' || local_name[17] != 'C')
        return false;
    return hex_decode(local_name[1 .. 17], hash[]) == 8;
}

// NFC authorises this otherwise unsigned pairing request.
void write_add_key_request(ref ProtoWriter message, const(ubyte)[] pubkey_xy)
{
    enum uint role_owner = 2;
    enum uint form_factor_cloud_key = 9;
    enum uint signature_type_present_key = 2;

    message.varint(3, signature_type_present_key);
    size_t unsigned = message.length;
    message.varint(1, form_factor_cloud_key);
    message.close(6, unsigned);
    size_t permission = message.length;
    message.varint(4, role_owner);
    size_t key = message.length;
    write_public_key(message, pubkey_xy);
    message.close(1, key);
    message.close(5, permission);
    message.close(16, unsigned);
    message.close(2, unsigned);
    message.close(1, 0);
}

void write_session_info_request(ref ProtoWriter message, TeslaDomain domain, const(ubyte)[] pubkey_xy, const(ubyte)[] routing_address, const(ubyte)[] uuid)
{
    assert(uuid.length == 16);

    message.bytes(51, uuid);
    size_t request = message.length;
    write_public_key(message, pubkey_xy);
    message.close(14, request);
    write_addresses(message, domain, routing_address);
}

void write_signed_message(ref ProtoWriter message, TeslaDomain domain, const(ubyte)[] ciphertext, const(ubyte)[] pubkey_xy, const(ubyte)[] epoch, const(ubyte)[] nonce, uint counter, uint expires_at, const(ubyte)[] tag, const(ubyte)[] routing_address, const(ubyte)[] uuid, uint flags)
{
    assert(epoch.length == 16);
    assert(nonce.length == 12);
    assert(tag.length == 16);
    assert(uuid.length == 16);

    if (flags != 0)
        message.varint(52, flags);
    message.bytes(51, uuid);
    size_t signature = message.length;
    message.bytes(5, tag);
    message.fixed32(4, expires_at);
    message.varint(3, counter);
    message.bytes(2, nonce);
    message.bytes(1, epoch);
    message.close(5, signature);
    size_t identity = message.length;
    write_public_key(message, pubkey_xy);
    message.close(1, identity);
    message.close(13, signature);
    message.bytes(10, ciphertext);
    write_addresses(message, domain, routing_address);
}

void write_action(ref ProtoWriter action, VehicleCommandKind kind, int value, bool enabled, float celsius)
{
    uint field;
    final switch (kind) with (VehicleCommandKind)
    {
        case unknown:
            assert(false, "not a command");
        case get_charge_state:
            action.close(2, 0);
            field = 1;
            break;
        case get_climate_state:
            action.close(3, 0);
            field = 1;
            break;
        case get_vehicle_state:
            // one category per request; the vehicle rejects a combined query with RESPONSE_MTU_EXCEEDED
            static immutable ubyte[4] categories = [4, 7, 8, 14];
            action.close(categories[value], 0);
            field = 1;
            break;
        case charging_start:
            action.close(2, 0);
            field = 6;
            break;
        case charging_stop:
            action.close(5, 0);
            field = 6;
            break;
        case climate_power:
            action.varint(1, enabled);
            field = 10;
            break;
        case climate_temperature:
            uint bits = *cast(const(uint)*)&celsius;
            action.fixed32(7, bits);
            action.fixed32(6, bits);
            size_t level = action.length;
            action.close(3, level);
            action.close(5, level);
            field = 14;
            break;
        case schedule_charging:
            action.varint(2, value);
            action.varint(1, enabled);
            field = 41;
            break;
        case set_charging_amps:
            action.varint(1, value);
            field = 43;
            break;
    }
    action.close(field, 0);
    action.close(2, 0);
}

struct CommandResponse
{
    bool has_status;
    bool has_vehicle_data;
    uint result;
    const(char)[] reason;
}

// the slices borrow from the payload
bool decode_carserver_response(const(ubyte)[] payload, out CommandResponse response)
{
    ProtoReader message = ProtoReader(payload);
    while (message.next())
    {
        if (message.wire != WireType.length_delimited)
            continue;
        if (message.id == vehicle_data_field)
            response.has_vehicle_data = true;
        else if (message.id == 1)
        {
            response.has_status = true;
            ProtoReader status = ProtoReader(message.bytes);
            while (status.next())
            {
                if (status.id == 1 && status.wire == WireType.varint)
                    response.result = cast(uint)status.value;
                else if (status.id == 2 && status.wire == WireType.length_delimited)
                {
                    ProtoReader reason = ProtoReader(status.bytes);
                    while (reason.next())
                        if (reason.id == 1 && reason.wire == WireType.length_delimited)
                            response.reason = cast(const(char)[])reason.bytes;
                    if (reason.failed)
                        return false;
                }
            }
            if (status.failed)
                return false;
        }
    }
    return !message.failed;
}

// Finds every part of a reply that belongs to one group. Protobuf merges repeated messages.
struct VehicleDataReader
{
nothrow @nogc:

    this(const(ubyte)[] payload, uint group)
    {
        _reply = ProtoReader(payload);
        _group = group;
    }

    bool next()
    {
        while (true)
        {
            while (_data.next())
                if (_data.id == _group && _data.wire == WireType.length_delimited)
                    return true;
            if (_data.failed)
                return false;
            do
            {
                if (!_reply.next())
                    return false;
            }
            while (_reply.id != vehicle_data_field || _reply.wire != WireType.length_delimited);
            _data = ProtoReader(_reply.bytes);
        }
    }

    bool failed() const pure
        => _reply.failed || _data.failed;

    const(ubyte)[] bytes() const pure
        => _data.bytes;

private:
    ProtoReader _reply;
    ProtoReader _data;
    uint _group;
}

int charging_state_kind(ref const TeslaChargingState state) pure
{
    if (state.unknown.present) return 1;
    if (state.disconnected.present) return 2;
    if (state.no_power.present) return 3;
    if (state.starting.present) return 4;
    if (state.charging.present) return 5;
    if (state.complete.present) return 6;
    if (state.stopped.present) return 7;
    if (state.calibrating.present) return 8;
    return 0;
}

// the slices borrow from the message
struct RoutableResponse
{
nothrow @nogc:

    bool has_from_domain;
    bool has_status;
    bool has_response_signature;
    TeslaDomain from_domain;
    uint flags;
    uint signed_message_fault;
    uint response_counter;
    const(ubyte)[] to_address;
    const(ubyte)[] protobuf_message;
    const(ubyte)[] session_info;
    const(ubyte)[] session_info_tag;
    const(ubyte)[] request_uuid;
    const(ubyte)[] response_nonce;
    const(ubyte)[] response_tag;

    bool addressed_to(const(ubyte)[] routing_address) const pure
        => to_address == routing_address;

private:
    // path holds the ids of the enclosing messages, one byte each
    bool decode(const(ubyte)[] message, uint path)
    {
        ProtoReader field = ProtoReader(message);
        while (field.next())
        {
            if (field.id > ubyte.max)
                continue;
            uint id = path << 8 | field.id;
            switch (id << 3 | field.wire)
            {
                case nested!12:
                    has_status = true;
                    goto case nested!13;
                case nested!(13, 9):
                    has_response_signature = true;
                    goto case nested!13;
                case nested!6, nested!7, nested!13, nested!(13, 6):
                    if (!decode(field.bytes, id))
                        return false;
                    break;
                case nested!(6, 2):     to_address = field.bytes; break;
                case varint!(7, 1):     has_from_domain = true; from_domain = cast(TeslaDomain)field.value; break;
                case nested!10:         protobuf_message = field.bytes; break;
                case varint!(12, 2):    signed_message_fault = cast(uint)field.value; break;
                case nested!(13, 6, 1): session_info_tag = field.bytes; break;
                case nested!(13, 9, 1): response_nonce = field.bytes; break;
                case varint!(13, 9, 2): response_counter = cast(uint)field.value; break;
                case nested!(13, 9, 3): response_tag = field.bytes; break;
                case nested!15:         session_info = field.bytes; break;
                case nested!50:         request_uuid = field.bytes; break;
                case varint!52:         flags = cast(uint)field.value; break;
                default: break;
            }
        }
        return !field.failed;
    }
}

bool decode_routable_response(const(ubyte)[] message, out RoutableResponse response)
    => response.decode(message, 0);

// The GCM tag authenticates the response metadata as AAD.
bool decrypt_routable_response(ref const RoutableResponse response, const(ubyte)[] key, const(char)[] vin, const(ubyte)[] request_tag, ref Array!ubyte plaintext)
{
    if (!response.has_response_signature || !response.has_from_domain || response.response_nonce.length != 12 || response.response_tag.length != 16 || request_tag.length != 16)
        return false;

    SignedMetadata metadata;
    ubyte[32] aad = digest(response_metadata(metadata, response.from_domain, vin, response.response_counter, response.flags, request_tag, response.signed_message_fault));

    const(ubyte)[] ciphertext = response.protobuf_message;
    plaintext.resize(ciphertext.length);
    Result result = aes_gcm_decrypt(key, response.response_nonce, aad[], ciphertext, response.response_tag, plaintext[]);
    if (result.failed)
    {
        plaintext.clear();
        return false;
    }
    return true;
}

// the slices borrow from the message
struct SessionInfo
{
    uint counter;
    uint clock_time;
    uint status;    // 0 = OK, 1 = KEY_NOT_ON_WHITELIST
    const(ubyte)[] public_key;
    const(ubyte)[] epoch;
}

bool decode_session_info(const(ubyte)[] message, out SessionInfo info)
{
    ProtoReader field = ProtoReader(message);
    while (field.next())
    {
        if (field.id > ubyte.max)
            continue;
        switch (field.id << 3 | field.wire)
        {
            case varint!1:  info.counter = cast(uint)field.value; break;
            case nested!2:  info.public_key = field.bytes; break;
            case nested!3:  info.epoch = field.bytes; break;
            case fixed32!4: info.clock_time = cast(uint)field.value; break;
            case varint!5:  info.status = cast(uint)field.value; break;
            default: break;
        }
    }
    return !field.failed;
}


private:

enum uint vehicle_data_field = 2;

enum uint varint(path...) = field_key(WireType.varint, path);
enum uint nested(path...) = field_key(WireType.length_delimited, path);
enum uint fixed32(path...) = field_key(WireType.fixed32, path);

uint field_key(WireType wire, scope const(uint)[] path...) pure
{
    uint id;
    foreach (step; path)
        id = id << 8 | step;
    return id << 3 | wire;
}

// Tesla requires SEC1 uncompressed public keys: 0x04 || X || Y.
void write_public_key(ref ProtoWriter message, const(ubyte)[] pubkey_xy)
{
    assert(pubkey_xy.length == 64);
    static immutable ubyte[1] uncompressed = [0x04];
    size_t key = message.length;
    message.raw(pubkey_xy);
    message.raw(uncompressed[]);
    message.close(1, key);
}

void write_addresses(ref ProtoWriter message, TeslaDomain domain, const(ubyte)[] routing_address)
{
    assert(routing_address.length == 16);
    size_t from = message.length;
    message.bytes(2, routing_address);
    message.close(7, from);
    size_t to = message.length;
    message.varint(1, domain);
    message.close(6, to);
}

unittest
{
    import urt.crypto.aes : aes_gcm_encrypt;
    import urt.encoding : HexDecode;

    void encodes(string hex)(VehicleCommandKind kind, int value = 0, bool enabled = false, float celsius = 0)
    {
        ubyte[32] buffer;
        ProtoWriter action = ProtoWriter(buffer[]);
        write_action(action, kind, value, enabled, celsius);
        assert(action.data == HexDecode!hex);
    }
    encodes!"12040a021200"(VehicleCommandKind.get_charge_state);
    encodes!"12040a021a00"(VehicleCommandKind.get_climate_state);
    encodes!"12040a022200"(VehicleCommandKind.get_vehicle_state, 0);
    encodes!"12040a023a00"(VehicleCommandKind.get_vehicle_state, 1);
    encodes!"12040a024200"(VehicleCommandKind.get_vehicle_state, 2);
    encodes!"12040a027200"(VehicleCommandKind.get_vehicle_state, 3);
    encodes!"120432021200"(VehicleCommandKind.charging_start);
    encodes!"120432022a00"(VehicleCommandKind.charging_stop);
    encodes!"1205da02020810"(VehicleCommandKind.set_charging_amps, 16);
    encodes!"120452020801"(VehicleCommandKind.climate_power, 0, true);
    encodes!"120452020800"(VehicleCommandKind.climate_power, 0, false);
    encodes!"1210720e2a021a00350000a8413d0000a841"(VehicleCommandKind.climate_temperature, 0, false, 21);
    encodes!"1207ca020408011078"(VehicleCommandKind.schedule_charging, 120, true);

    CommandResponse response;
    static immutable ubyte[] accepted = HexDecode!"0a020800";
    assert(decode_carserver_response(accepted, response));
    assert(response.has_status && response.result == 0 && !response.has_vehicle_data);

    static immutable ubyte[] refused = HexDecode!"0a08080112040a026e6f";
    assert(decode_carserver_response(refused, response));
    assert(response.has_status && response.result == 1 && response.reason == "no");
    assert(!decode_carserver_response(refused[0 .. $ - 1], response));

    static immutable ubyte[] climate = HexDecode!"120b2209ad060000ac41f00601";
    assert(decode_carserver_response(climate, response));
    assert(!response.has_status && response.has_vehicle_data);

    static immutable ubyte[] repeated = HexDecode!"120622010122010212052201030a00";
    VehicleDataReader parts = VehicleDataReader(repeated, 4);
    foreach (ubyte expect; 1 .. 4)
        assert(parts.next() && parts.bytes == (&expect)[0 .. 1]);
    assert(!parts.next() && !parts.failed);

    ubyte[8] hash;
    tesla_vin_hash("5YJS0000000000000", hash);
    static immutable ubyte[8] expected_hash = HexDecode!"1a87a5a75f3df858";
    assert(hash == expected_hash);

    ubyte[8] parsed;
    assert(parse_tesla_local_name("S1a87a5a75f3df858C", parsed));
    assert(parsed == expected_hash);

    assert(!parse_tesla_local_name("S1a87a5a75f3df858X", parsed));  // wrong terminator
    assert(!parse_tesla_local_name("T1a87a5a75f3df858C", parsed));  // wrong prefix
    assert(!parse_tesla_local_name("S1a87a5a75f3df85", parsed));    // too short
    assert(!parse_tesla_local_name("S1a87a5a75f3dz858C", parsed));  // non-hex

    static immutable ubyte[] session_info_bytes = HexDecode!("0806124104c7a1f47138486aa4729971494878d33b1a24e39571f748a6e16c5955b3d877d3a6aaa0e955166474af5d32c410f439a2234137ad1bb085fd4e8813c958f11d971a104c463f9cc0d3d26906e982ed224adde6255a0a0000");

    SessionInfo info;
    assert(decode_session_info(session_info_bytes[], info));
    assert(info.counter == 6);
    assert(info.public_key.length == 65);
    assert(info.public_key[0] == 0x04);
    assert(info.epoch.length == 16);
    assert(info.clock_time == 2650);
    assert(info.status == 0);

    static immutable ubyte[16] K = HexDecode!"1b2fce19967b79db696f909cff89ea9a";
    static immutable ubyte[16] request_tag = HexDecode!"000102030405060708090a0b0c0d0e0f";
    static immutable ubyte[12] response_nonce = HexDecode!"101112131415161718191a1b";
    static immutable ubyte[16] response_uuid = HexDecode!"202122232425262728292a2b2c2d2e2f";
    static immutable ubyte[] response_plaintext = HexDecode!"12040a021200";
    enum uint response_counter = 23;
    enum uint response_flags = encrypt_response_mask;

    SignedMetadata response_fields;
    ubyte[32] response_aad = digest(response_metadata(response_fields, TeslaDomain.infotainment, "5YJ30123456789ABC", response_counter, response_flags, request_tag[], 0));

    Array!ubyte response_ciphertext;
    response_ciphertext.resize(response_plaintext.length);
    ubyte[16] response_tag = void;
    Result enc = aes_gcm_encrypt(K[], response_nonce[], response_aad[], response_plaintext, response_ciphertext[], response_tag[]);
    assert(enc.succeeded);

    Array!ubyte response_message;
    response_message ~= cast(ubyte)0x3A; // from_destination
    response_message ~= cast(ubyte)0x02;
    response_message ~= cast(ubyte)0x08;
    response_message ~= cast(ubyte)TeslaDomain.infotainment;
    response_message ~= cast(ubyte)0x52; // protobuf_message_as_bytes
    response_message ~= cast(ubyte)response_ciphertext.length;
    response_message ~= response_ciphertext[];
    response_message ~= cast(ubyte)0x6A; // signature_data
    response_message ~= cast(ubyte)0x24;
    response_message ~= cast(ubyte)0x4A; // AES_GCM_Response_data
    response_message ~= cast(ubyte)0x22;
    response_message ~= cast(ubyte)0x0A; // nonce
    response_message ~= cast(ubyte)response_nonce.length;
    response_message ~= response_nonce[];
    response_message ~= cast(ubyte)0x10; // counter
    response_message ~= cast(ubyte)response_counter;
    response_message ~= cast(ubyte)0x1A; // tag
    response_message ~= cast(ubyte)response_tag.length;
    size_t tag_at = response_message.length;
    response_message ~= response_tag[];
    response_message ~= cast(ubyte)0x92; // request_uuid, field 50
    response_message ~= cast(ubyte)0x03;
    response_message ~= cast(ubyte)response_uuid.length;
    response_message ~= response_uuid[];
    response_message ~= cast(ubyte)0xA0; // flags, field 52
    response_message ~= cast(ubyte)0x03;
    response_message ~= cast(ubyte)response_flags;

    RoutableResponse routable;
    assert(decode_routable_response(response_message[], routable));
    assert(routable.has_from_domain);
    assert(routable.from_domain == TeslaDomain.infotainment);
    assert(routable.has_response_signature);
    assert(routable.response_counter == response_counter);
    assert(routable.flags == response_flags);
    assert(routable.request_uuid == response_uuid[]);
    assert(routable.response_nonce == response_nonce[]);
    assert(routable.response_tag == response_tag[]);

    Array!ubyte decrypted;
    assert(decrypt_routable_response(routable, K[], "5YJ30123456789ABC", request_tag[], decrypted));
    assert(decrypted[] == response_plaintext);

    response_message[tag_at] ^= 1;
    assert(decode_routable_response(response_message[], routable));
    Array!ubyte rejected;
    assert(!decrypt_routable_response(routable, K[], "5YJ30123456789ABC", request_tag[], rejected));
    assert(!decode_routable_response(response_message[0 .. tag_at + 1], routable));
}

unittest
{
    import urt.encoding : HexDecode;

    static ubyte[64] pub_xy = () { ubyte[64] a; foreach (i; 0 .. 64) a[i] = cast(ubyte)i; return a; }();
    ubyte[256] buffer;
    ProtoWriter message;
    static ubyte[16] ra = () { ubyte[16] a; foreach (i; 0 .. 16) a[i] = cast(ubyte)(0x40 + i); return a; }();
    static ubyte[16] uu = () { ubyte[16] a; foreach (i; 0 .. 16) a[i] = cast(ubyte)(0x50 + i); return a; }();
    static ubyte[16] ep = () { ubyte[16] a; foreach (i; 0 .. 16) a[i] = cast(ubyte)(0x60 + i); return a; }();
    static ubyte[12] no = () { ubyte[12] a; foreach (i; 0 .. 12) a[i] = cast(ubyte)(0x70 + i); return a; }();
    static ubyte[16] tg = () { ubyte[16] a; foreach (i; 0 .. 16) a[i] = cast(ubyte)(0x80 + i); return a; }();
    static immutable ubyte[6] ct = [1,2,3,4,5,6];

    message = ProtoWriter(buffer[]);
    write_add_key_request(message, pub_xy[]);
    assert(message.data == HexDecode!(
        "0A54125082014D2A470A430A4104000102030405060708090A0B0C0D0E0F1011121314151617"
        ~ "18191A1B1C1D1E1F202122232425262728292A2B2C2D2E2F303132333435363738393A3B3C3D3E3F"
        ~ "2002320208091802"));

    message = ProtoWriter(buffer[]);
    write_session_info_request(message, TeslaDomain.vehicle_security, pub_xy[], ra[], uu[]);
    assert(message.data == HexDecode!(
        "320208023A121210404142434445464748494A4B4C4D4E4F72430A4104000102030405060708"
        ~ "090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F202122232425262728292A2B2C2D2E2F"
        ~ "303132333435363738393A3B3C3D3E3F9A0310505152535455565758595A5B5C5D5E5F"));

    message = ProtoWriter(buffer[]);
    write_session_info_request(message, TeslaDomain.infotainment, pub_xy[], ra[], uu[]);
    assert(message.data == HexDecode!(
        "320208033A121210404142434445464748494A4B4C4D4E4F72430A4104000102030405060708"
        ~ "090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F202122232425262728292A2B2C2D2E2F"
        ~ "303132333435363738393A3B3C3D3E3F9A0310505152535455565758595A5B5C5D5E5F"));

    message = ProtoWriter(buffer[]);
    write_signed_message(message, TeslaDomain.infotainment, ct[], pub_xy[], ep[], no[], 7, 2655, tg[], ra[], uu[], 0);
    assert(message.data == HexDecode!(
        "320208033A121210404142434445464748494A4B4C4D4E4F52060102030405066A80010A430A"
        ~ "4104000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F2021222324"
        ~ "25262728292A2B2C2D2E2F303132333435363738393A3B3C3D3E3F2A390A106061626364656667"
        ~ "68696A6B6C6D6E6F120C707172737475767778797A7B1807255F0A00002A1080818283848586"
        ~ "8788898A8B8C8D8E8F9A0310505152535455565758595A5B5C5D5E5F"));

    message = ProtoWriter(buffer[]);
    write_signed_message(message, TeslaDomain.infotainment, ct[], pub_xy[], ep[], no[], 300, 2655, tg[], ra[], uu[], encrypt_response_mask);
    assert(message.data == HexDecode!(
        "320208033A121210404142434445464748494A4B4C4D4E4F52060102030405066A81010A430A"
        ~ "4104000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F2021222324"
        ~ "25262728292A2B2C2D2E2F303132333435363738393A3B3C3D3E3F2A3A0A106061626364656667"
        ~ "68696A6B6C6D6E6F120C707172737475767778797A7B18AC02255F0A00002A1080818283848586"
        ~ "8788898A8B8C8D8E8F9A0310505152535455565758595A5B5C5D5E5FA00302"));
}
