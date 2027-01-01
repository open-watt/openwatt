module protocol.tesla.twc;

nothrow @nogc:


// a message opens with its type
enum TWCMessageType : ushort
{
    MasterLinkReady1 = 0xFCE1,
    MasterLinkReady2 = 0xFBE2,
    SlaveLinkReady = 0xFDE2,
    MasterHeartbeat = 0xFBE0,
    SlaveHeartbeat = 0xFDE0,
    ReqChargeInfo = 0xFBEB,
    Req_FBEC = 0xFBEC,
    ReqTWCSerialNumber = 0xFBED,
    ReqVIN1 = 0xFBEE,
    ReqVIN2 = 0xFBEF,
    ReqVIN3 = 0xFBF1,
    ChargeInfo = 0xFDEB,
    _FDEC = 0xFDEC,
    TWCSerialNumber = 0xFDED,
    VIN1 = 0xFDEE,
    VIN2 = 0xFDEF,
    VIN3 = 0xFDF1,
}

enum TWCState : ubyte
{
    Ready = 0,
    Charging,
    Error,
    PluggedIn_DoNotCharge,
    PluggedIn_ChargeScheduled,
    Busy,               // ???
    RaisingCurrent,
    LoweringCurrent,
    StartingToCharge,   // ???
    LimitCurrent,
    _A,                 // ??? Amp adjustment period complete? It sends this sometimes...
    _B,
    _C,
    _D,
    _E,
    _F                  // ??? Reported once, no idea!
}

// reads a message where it lies; each group of fields belongs to the types named above it
struct TWCMessage
{
pure nothrow @nogc:
    const(ubyte)[] data;    // without the checksum

    bool valid() const
    {
        if (data.length < 13)
            return false;
        switch (type)
        {
            case TWCMessageType.MasterHeartbeat:
            case TWCMessageType.SlaveHeartbeat:
                return state <= TWCState.max;
            case TWCMessageType.ChargeInfo:
            case TWCMessageType.TWCSerialNumber:
            case TWCMessageType.VIN1:
            case TWCMessageType.VIN2:
            case TWCMessageType.VIN3:
                return data.length == 19;
            case TWCMessageType.MasterLinkReady1:
            case TWCMessageType.MasterLinkReady2:
            case TWCMessageType.SlaveLinkReady:
            case TWCMessageType.ReqChargeInfo:
            case TWCMessageType.Req_FBEC:
            case TWCMessageType.ReqTWCSerialNumber:
            case TWCMessageType.ReqVIN1:
            case TWCMessageType.ReqVIN2:
            case TWCMessageType.ReqVIN3:
            case TWCMessageType._FDEC:
                return true;
            default:
                return false;
        }
    }

    TWCMessageType type() const
        => cast(TWCMessageType)word(0);
    bool from_master() const
        => data[0] != 0xFD;
    ushort sender() const
        => word(2);
    // 0 for a broadcast
    ushort receiver() const
        => type == TWCMessageType.SlaveHeartbeat || (data[0] == 0xFB && type != TWCMessageType.MasterLinkReady2) ? word(4) : 0;

    // SlaveLinkReady; currents are in A * 100
    ushort max_current() const
        => word(5);

    // MasterHeartbeat and SlaveHeartbeat; the state says which currents are present
    TWCState state() const
        => cast(TWCState)data[6];
    ushort offered_current() const
        => state_in(1 << TWCState.Busy | 1 << TWCState.StartingToCharge | 1 << TWCState.LimitCurrent) ? word(7) : 0;
    bool has_accepted_current() const
        => state_in(measuring_states | 1 << TWCState.Ready | 1 << TWCState.PluggedIn_DoNotCharge);
    ushort accepted_current() const
        => has_accepted_current ? word(7) : 0;
    bool has_measured_current() const
        => state_in(measuring_states);
    ushort measured_current() const
        => has_measured_current ? word(9) : 0;

    // ChargeInfo
    uint lifetime_energy() const    // kWh
        => word(4) << 16 | word(6);
    ushort voltage(size_t phase) const
        => word(8 + phase * 2);
    ushort coarse_current() const   // sent in half amps
        => cast(ushort)(data[14] * 50);

    // TWCSerialNumber
    const(char)[] serial_number() const
        => cast(const(char)[])data[4 .. 15];
    // letters and digits, which may be padded at the end
    bool has_serial_number() const
    {
        import urt.string.ascii : is_alpha_numeric;

        const(char)[] text = serial_number;
        while (text.length && (text[$ - 1] == 0 || text[$ - 1] == ' '))
            text = text[0 .. $ - 1];
        foreach (c; text)
            if (!is_alpha_numeric(c))
                return false;
        return text.length != 0;
    }

    // VIN1, VIN2 and VIN3 carry 7, 7 and 3 characters, or zeros with no car
    bool has_vin() const
        => data[4] != 0;
    const(char)[] vin() const
        => cast(const(char)[])data[4 .. type == TWCMessageType.VIN3 ? 7 : 11];

private:
    enum uint measuring_states = 1 << TWCState.Charging | 1 << TWCState.RaisingCurrent | 1 << TWCState.LoweringCurrent | 1 << TWCState.LimitCurrent | 1 << TWCState._A;

    bool state_in(uint states) const
        => (states >> state & 1) != 0;

    ushort word(size_t offset) const
        => cast(ushort)(data[offset] << 8 | data[offset + 1]);
}

unittest
{
    import urt.endian : nativeToBigEndian;

    static immutable ubyte[13] short_heartbeat = [0xFD, 0xE0, 0x12, 0x34, 0x77, 0x77, TWCState.Charging, 0x06, 0x40, 0x05, 0xDC, 0, 0];
    TWCMessage msg = TWCMessage(short_heartbeat[]);
    assert(msg.valid && !msg.from_master && msg.sender == 0x1234 && msg.receiver == 0x7777);
    assert(msg.accepted_current == 1600 && msg.measured_current == 1500);
    assert(!TWCMessage(short_heartbeat[0 .. 12]).valid && !TWCMessage(null).valid);

    ubyte[19] wire = 0;
    void set(TWCMessageType type)
    {
        wire[0] = type >> 8;
        wire[1] = type & 0xFF;
    }
    // the currents each state carries: offered by a master, accepted and measured by a charger
    static immutable ubyte[16] currents = [2, 6, 0, 2, 0, 1, 6, 6, 1, 7, 6, 0, 0, 0, 0, 0];
    wire[7 .. 9] = ushort(500).nativeToBigEndian;
    wire[9 .. 11] = ushort(600).nativeToBigEndian;
    set(TWCMessageType.SlaveHeartbeat);
    foreach (ubyte state, carried; currents)
    {
        wire[6] = state;
        msg = TWCMessage(wire[0 .. 15]);
        assert(msg.valid && msg.state == state);
        assert(msg.offered_current == (carried & 1 ? 500 : 0));
        assert(msg.has_accepted_current == ((carried & 2) != 0) && msg.accepted_current == (carried & 2 ? 500 : 0));
        assert(msg.has_measured_current == ((carried & 4) != 0) && msg.measured_current == (carried & 4 ? 600 : 0));
    }
    wire[6] = 16;
    assert(!msg.valid);

    wire = 0;
    wire[4 .. 8] = 123_456.nativeToBigEndian;
    wire[9] = 240;
    wire[11] = 241;
    wire[13] = 242;
    wire[14] = 31;
    set(TWCMessageType.ChargeInfo);
    msg = TWCMessage(wire[]);
    assert(msg.valid && !msg.receiver && msg.lifetime_energy == 123_456 && msg.coarse_current == 1550);
    assert(msg.voltage(0) == 240 && msg.voltage(1) == 241 && msg.voltage(2) == 242);
    assert(!TWCMessage(wire[0 .. 15]).valid);

    wire[4 .. 15] = cast(const(ubyte)[])"A12B3456789";
    set(TWCMessageType.TWCSerialNumber);
    assert(msg.valid && msg.has_serial_number && msg.serial_number == "A12B3456789");
    wire[14] = 0;
    assert(msg.has_serial_number);
    wire[8] = 0;
    assert(!msg.has_serial_number);
    wire[8] = 0xFF;
    assert(!msg.has_serial_number);
    wire[4 .. 15] = 0;
    assert(!msg.has_serial_number);
    wire[4 .. 15] = ' ';
    assert(!msg.has_serial_number);
    wire[4 .. 15] = cast(const(ubyte)[])"A12B3456789";
    set(TWCMessageType.VIN2);
    assert(msg.has_vin && msg.vin == "A12B345");
    set(TWCMessageType.VIN3);
    assert(msg.vin == "A12");
    wire[4] = 0;
    assert(!msg.has_vin);

    set(TWCMessageType.SlaveLinkReady);
    wire[5 .. 7] = ushort(3200).nativeToBigEndian;
    assert(msg.valid && msg.max_current == 3200 && !msg.receiver);
    foreach (type; [TWCMessageType.MasterLinkReady1, TWCMessageType.MasterLinkReady2])
    {
        set(type);
        assert(msg.valid && msg.from_master && !msg.receiver);
    }
    wire[4 .. 6] = ushort(0x1234).nativeToBigEndian;
    set(TWCMessageType.ReqVIN3);
    assert(msg.valid && msg.from_master && msg.receiver == 0x1234);
    wire[1] = 0xF0;
    assert(!msg.valid);
}
