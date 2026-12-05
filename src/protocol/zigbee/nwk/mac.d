module protocol.zigbee.nwk.mac;

version (zigbee_nwk):

import urt.endian;

import router.iface.mac;
import router.iface.wpan;

nothrow @nogc:


enum MacCommand : ubyte
{
    association_request = 0x01,
    association_response = 0x02,
    disassociation = 0x03,
    data_request = 0x04,
    pan_id_conflict = 0x05,
    orphan = 0x06,
    beacon_request = 0x07,
    coordinator_realignment = 0x08,
}

enum MacCapability : ubyte
{
    alternate_coordinator = 0x01,
    full_function = 0x02,
    mains_power = 0x04,
    rx_on_when_idle = 0x08,
    security = 0x40,
    allocate_address = 0x80,
}

enum ubyte zigbee_stack_profile_pro = 2;

// the longest MAC frame the radio takes: aMaxPhyPacketSize less the FCS
enum size_t mac_max_frame = 125;
enum size_t mac_data_header = 9;

// Zigbee holds extended addresses in on-air order; the radio layer holds them in display order
EUI64 reverse_eui(EUI64 eui) pure
{
    EUI64 r;
    foreach (i; 0 .. 8)
        r.b[i] = eui.b[7 - i];
    return r;
}

size_t format_mac_data_header(ubyte[] buffer, ubyte sequence, ushort pan_id, ushort dst, ushort src, bool ack_request) pure
{
    buffer[0] = ack_request ? 0x61 : 0x41;
    buffer[1] = 0x88;
    buffer[2] = sequence;
    buffer[3 .. 5] = pan_id.nativeToLittleEndian;
    buffer[5 .. 7] = dst.nativeToLittleEndian;
    buffer[7 .. 9] = src.nativeToLittleEndian;
    return mac_data_header;
}

size_t format_beacon_request(ubyte[] buffer, ubyte sequence) pure
{
    buffer[0] = 0x03;
    buffer[1] = 0x08;
    buffer[2] = sequence;
    buffer[3 .. 5] = wpan_broadcast_pan.nativeToLittleEndian;
    buffer[5 .. 7] = wpan_broadcast_short.nativeToLittleEndian;
    buffer[7] = MacCommand.beacon_request;
    return 8;
}

// self is in on-air order
size_t format_association_request(ubyte[] buffer, ubyte sequence, ushort pan_id, ushort coordinator, ref const EUI64 self, ubyte capability) pure
{
    buffer[0] = 0x23;
    buffer[1] = 0xC8;
    buffer[2] = sequence;
    buffer[3 .. 5] = pan_id.nativeToLittleEndian;
    buffer[5 .. 7] = coordinator.nativeToLittleEndian;
    buffer[7 .. 9] = wpan_broadcast_pan.nativeToLittleEndian;
    buffer[9 .. 17] = self.b;
    buffer[17] = MacCommand.association_request;
    buffer[18] = capability;
    return 19;
}

// both addresses are in on-air order
size_t format_association_response(ubyte[] buffer, ubyte sequence, ushort pan_id, ref const EUI64 device, ref const EUI64 self, ushort address, ubyte status) pure
{
    buffer[0] = 0x63;
    buffer[1] = 0xCC;
    buffer[2] = sequence;
    buffer[3 .. 5] = pan_id.nativeToLittleEndian;
    buffer[5 .. 13] = device.b;
    buffer[13 .. 21] = self.b;
    buffer[21] = MacCommand.association_response;
    buffer[22 .. 24] = address.nativeToLittleEndian;
    buffer[24] = status;
    return 25;
}

// a beaconless PAN's answer to a beacon request: no superframe, nothing pending
size_t format_beacon(ubyte[] buffer, ubyte sequence, ushort pan_id, ushort self, ref const ZigbeeBeacon beacon) pure
{
    buffer[0] = 0x00;
    buffer[1] = 0x80;
    buffer[2] = sequence;
    buffer[3 .. 5] = pan_id.nativeToLittleEndian;
    buffer[5 .. 7] = self.nativeToLittleEndian;
    buffer[7 .. 9] = beacon.superframe.nativeToLittleEndian;
    buffer[9] = 0;
    buffer[10] = 0;
    buffer[11] = 0;
    buffer[12] = cast(ubyte)(beacon.stack_profile | (beacon.protocol_version << 4));
    buffer[13] = beacon.capacity;
    buffer[14 .. 22] = beacon.extended_pan_id.b;
    buffer[22 .. 25] = 0xFF;
    buffer[25] = beacon.update_id;
    return 26;
}

// polls the coordinator by extended address, as a device without a short address must
size_t format_data_request(ubyte[] buffer, ubyte sequence, ushort pan_id, ushort coordinator, ref const EUI64 self) pure
{
    buffer[0] = 0x63;
    buffer[1] = 0xC8;
    buffer[2] = sequence;
    buffer[3 .. 5] = pan_id.nativeToLittleEndian;
    buffer[5 .. 7] = coordinator.nativeToLittleEndian;
    buffer[7 .. 15] = self.b;
    buffer[15] = MacCommand.data_request;
    return 16;
}

size_t format_data_request(ubyte[] buffer, ubyte sequence, ushort pan_id, ushort coordinator, ushort self) pure
{
    size_t offset = format_mac_data_header(buffer, sequence, pan_id, coordinator, self, true);
    buffer[0] = 0x63;
    buffer[offset] = MacCommand.data_request;
    return offset + 1;
}


// a beacon's superframe specification and Zigbee payload (Zigbee specification 3.6.7)
struct ZigbeeBeacon
{
nothrow @nogc:

    EUI64 extended_pan_id;      // on-air order
    ushort superframe;
    ubyte stack_profile;
    ubyte protocol_version;
    ubyte capacity;
    ubyte update_id;

    bool permit_join() const pure
        => (superframe & 0x8000) != 0;
    bool pan_coordinator() const pure
        => (superframe & 0x4000) != 0;
    bool router_capacity() const pure
        => (capacity & 0x04) != 0;
    ubyte depth() const pure
        => (capacity >> 3) & 0xF;
    bool end_device_capacity() const pure
        => (capacity & 0x80) != 0;

    bool parse(const(ubyte)[] payload) pure
    {
        if (payload.length < 4)
            return false;
        superframe = payload[0 .. 2][0 .. 2].littleEndianToNative!ushort;
        size_t offset = 2;

        ubyte gts = payload[offset++];
        if (gts & 7)
            offset += 1 + (gts & 7) * 3;
        if (payload.length <= offset)
            return false;
        ubyte pending = payload[offset++];
        offset += (pending & 7) * 2 + ((pending >> 4) & 7) * 8;

        if (payload.length < offset + 15 || payload[offset] != 0)
            return false;
        stack_profile = payload[offset + 1] & 0xF;
        protocol_version = payload[offset + 1] >> 4;
        capacity = payload[offset + 2];
        extended_pan_id.b = payload[offset + 3 .. offset + 11];
        update_id = payload[offset + 14];
        return true;
    }
}


unittest
{
    ubyte[32] buffer = void;
    WpanFrame h;

    assert(format_mac_data_header(buffer[], 0x2A, 0x1234, 0x0000, 0x5678, true) == 9);
    assert(h.parse(buffer[0 .. 9]) == 9);
    assert(h.frame_type == WpanFrameType.data && (h.frame_control & 0x20) && h.pan_compression);
    assert(h.dst_pan == 0x1234 && h.src_pan == 0x1234 && h.dst.ul == 0x0000 && h.src.ul == 0x5678);
    format_mac_data_header(buffer[], 0x2A, 0x1234, 0xFFFF, 0x5678, false);
    assert(h.parse(buffer[0 .. 9]) == 9 && !(h.frame_control & 0x20) && h.dst.ul == 0xFFFF);

    static immutable ubyte[8] beacon_request = [0x03, 0x08, 0x05, 0xFF, 0xFF, 0xFF, 0xFF, 0x07];
    assert(format_beacon_request(buffer[], 5) == 8 && buffer[0 .. 8] == beacon_request);

    EUI64 self = EUI64(0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01);
    assert(format_association_request(buffer[], 1, 0x1234, 0x0000, self, 0x8C) == 19);
    assert(h.parse(buffer[0 .. 19]) == 17);
    assert(h.frame_type == WpanFrameType.command && (h.frame_control & 0x20) && !h.pan_compression);
    assert(h.dst_pan == 0x1234 && h.dst_mode == WpanAddressMode.short_ && h.src_pan == wpan_broadcast_pan);
    assert(h.src_mode == WpanAddressMode.extended && h.src == reverse_eui(self));
    assert(buffer[17] == MacCommand.association_request && buffer[18] == 0x8C);

    assert(format_data_request(buffer[], 2, 0x1234, 0x0000, self) == 16);
    assert(h.parse(buffer[0 .. 16]) == 15 && h.pan_compression && h.src_pan == 0x1234 && h.src == reverse_eui(self));
    assert(buffer[15] == MacCommand.data_request);

    static immutable ubyte[25] response = [0x63, 0xCC, 0x09, 0x34, 0x12, 0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01,
                                           0x18, 0x17, 0x16, 0x15, 0x14, 0x13, 0x12, 0x11, 0x02, 0x21, 0x4E, 0x00];
    EUI64 parent = EUI64(0x18, 0x17, 0x16, 0x15, 0x14, 0x13, 0x12, 0x11);
    assert(format_association_response(buffer[], 9, 0x1234, self, parent, 0x4E21, 0) == 25 && buffer[0 .. 25] == response);
    assert(h.parse(buffer[0 .. 25]) == 21 && h.dst == reverse_eui(self) && h.src == reverse_eui(parent));

    assert(format_data_request(buffer[], 3, 0x1234, 0x0000, ushort(0x5678)) == 10);
    assert(h.parse(buffer[0 .. 10]) == 9 && h.frame_type == WpanFrameType.command && h.src.ul == 0x5678);

    // a coordinator's beacon: joining permitted, PAN coordinator, stack profile 2, room for routers and end devices
    static immutable ubyte[19] beacon = [0xFF, 0xCF, 0x00, 0x00,
                                         0x00, 0x22, 0x84,
                                         0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11,
                                         0xFF, 0xFF, 0xFF, 0x03];
    ZigbeeBeacon b;
    assert(b.parse(beacon[]));
    assert(b.permit_join && b.pan_coordinator && b.stack_profile == zigbee_stack_profile_pro && b.protocol_version == 2);
    assert(b.router_capacity && b.end_device_capacity && b.depth == 0 && b.update_id == 3);
    assert(b.extended_pan_id == EUI64(0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11));
    assert(!b.parse(beacon[0 .. 18]));
    static immutable ubyte[7] beacon_header = [0x00, 0x80, 0x04, 0x34, 0x12, 0x00, 0x00];
    assert(format_beacon(buffer[], 4, 0x1234, 0x0000, b) == 26 && buffer[0 .. 7] == beacon_header && buffer[7 .. 26] == beacon);
    assert(h.parse(buffer[0 .. 26]) == 7 && h.frame_type == WpanFrameType.beacon && h.src_pan == 0x1234);

    // pending addresses ahead of the payload are stepped over; a non-Zigbee protocol id is refused
    ubyte[21] with_pending = void;
    with_pending[0 .. 3] = beacon[0 .. 3];
    with_pending[3] = 0x01;
    with_pending[4] = 0x34;
    with_pending[5] = 0x12;
    with_pending[6 .. 21] = beacon[4 .. 19];
    assert(b.parse(with_pending[]) && b.update_id == 3);
    with_pending[6] = 1;
    assert(!b.parse(with_pending[]));
}
