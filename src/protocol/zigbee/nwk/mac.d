module protocol.zigbee.nwk.mac;

version (zigbee_nwk):

import router.iface.mac;
import router.iface.wpan;

import protocol.zigbee.nwk.frame;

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

// frame controls of everything sent, for addresses laid out as the name says; all but the beacon start with a PAN and a destination
enum MacControl : ushort
{
    data = 0x8861,                  // short to short, acknowledged
    broadcast = 0x8841,
    beacon = 0x8000,                // from short
    beacon_request = 0x0803,        // to short, from nobody
    association_request = 0xC823,   // to short, from extended in no PAN
    association_response = 0xCC63,  // extended to extended
    poll = 0x8863,                  // short to short
    poll_unnamed = 0xC863,          // to short, from extended
    frame_pending = 0x0010,         // set in any of them: there is more to ask for
}

// in a beacon's superframe specification
enum ushort superframe_permit_join = 0x8000;

// the Zigbee payload of a beacon (Zigbee specification 3.6.7)
enum BeaconField : ubyte
{
    protocol = 0,
    profile = 1,            // and the NWK protocol version above it
    capacity = 2,
    extended_pan_id = 3,
    end = 15,
}

enum ubyte beacon_router_capacity = 0x04;
enum ubyte beacon_end_device_capacity = 0x80;

// Zigbee holds extended addresses in on-air order; the radio layer holds them in display order
EUI64 reverse_eui(EUI64 eui) pure
{
    EUI64 r;
    foreach (i; 0 .. 8)
        r.b[i] = eui.b[7 - i];
    return r;
}

// finds the Zigbee payload of a beacon behind its superframe, slot and pending address fields; null if there is none
const(ubyte)* zigbee_beacon(const(ubyte)[] payload) pure
{
    if (payload.length < 4)
        return null;
    size_t at = 3;
    if (payload[2] & 7)
        at += 1 + (payload[2] & 7) * 3;
    if (payload.length <= at)
        return null;
    ubyte pending = payload[at++];
    at += (pending & 7) * 2 + ((pending >> 4) & 7) * 8;
    if (payload.length < at + BeaconField.end)
        return null;
    const(ubyte)* beacon = &payload[at];
    return beacon[BeaconField.protocol] == 0 && beacon[BeaconField.profile] == (zigbee_stack_profile_pro | (nwk_protocol_version << 4)) ? beacon : null;
}


unittest
{
    // a coordinator's beacon: joining permitted, PAN coordinator, stack profile 2, room for routers and end devices
    static immutable ubyte[19] beacon = [0xFF, 0xCF, 0x00, 0x00,
                                         0x00, 0x22, 0x84,
                                         0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11,
                                         0xFF, 0xFF, 0xFF, 0x03];
    assert(zigbee_beacon(beacon[]) is &beacon[4]);
    foreach (n; 0 .. 19)
        assert(!zigbee_beacon(beacon[0 .. n]));

    // guaranteed slots and pending addresses ahead of the payload are stepped over; a non-Zigbee protocol id is refused
    ubyte[33] busy = 0;
    busy[2] = 0x01;
    busy[7] = 0x11;
    busy[18 .. 33] = beacon[4 .. 19];
    assert(zigbee_beacon(busy[]) is &busy[18]);
    assert(!zigbee_beacon(busy[0 .. 32]) && !zigbee_beacon(busy[0 .. 7]));
    busy[18] = 1;
    assert(!zigbee_beacon(busy[]));

    assert(reverse_eui(EUI64(1, 2, 3, 4, 5, 6, 7, 8)) == EUI64(8, 7, 6, 5, 4, 3, 2, 1));
}
