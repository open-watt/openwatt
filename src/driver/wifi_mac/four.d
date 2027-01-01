module driver.wifi_mac.four;

@nogc nothrow pure:

private bool individual(scope const(ubyte)[] mac)
{
    static immutable ubyte[6] zero;
    return mac.length == 6 && !(mac[0] & 1) && mac != zero[];
}

// For HTT native Wi-Fi (1). Firmware supplies QoS control from the TID.
// Source and destination slices must not overlap the output buffer.
size_t encode(scope ubyte[] dst, scope const(ubyte)[] frame,
              scope const(ubyte)[] receiver, scope const(ubyte)[] transmitter,
              bool secured)
{
    if (frame.length < 14 || dst.length < 38 || frame.length > dst.length - 24 ||
        !individual(receiver) || !individual(transmitter) || receiver == transmitter ||
        !individual(frame[6 .. 12]))
        return 0;
    const kind = frame[12] << 8 | frame[13];
    if (kind < 1536 || kind == 0x888e)
        return 0;
    dst[0] = 8;
    dst[1] = cast(ubyte)(secured ? 0x43 : 3);
    dst[2 .. 4] = 0;
    dst[4 .. 10] = receiver;
    dst[10 .. 16] = transmitter;
    dst[16 .. 22] = frame[0 .. 6];
    dst[22 .. 24] = 0;
    dst[24 .. 30] = frame[6 .. 12];
    static immutable ubyte[6] snap = [0xaa, 0xaa, 3, 0, 0, 0];
    dst[30 .. 36] = snap[];
    if (kind == 0x80f3 || kind == 0x8137)
        dst[35] = 0xf8;
    dst[36 .. frame.length + 24] = frame[12 .. $];
    return frame.length + 24;
}

// RX descriptor header status, after peer ownership, decryption and replay
// checks. Compare the original addresses only for an unaggregated MSDU.
bool matches(scope const(ubyte)[] hdr, scope const(ubyte)[] frame,
             scope const(ubyte)[] local, scope const(ubyte)[] peer, bool secured)
{
    if (hdr.length < 30 || frame.length < 14 || !individual(local) ||
        !individual(peer) || local == peer || !individual(frame[6 .. 12]) ||
        (hdr[0] != 8 && hdr[0] != 0x88) || (hdr[1] & 0x47) != (secured ? 0x43 : 3) ||
        (hdr[22] & 15) || (hdr[0] == 0x88 && (hdr.length < 32 || (hdr[30] & 128))))
        return false;
    return hdr[4 .. 10] == local && hdr[10 .. 16] == peer &&
           hdr[16 .. 22] == frame[0 .. 6] && hdr[24 .. 30] == frame[6 .. 12] &&
           frame[6 .. 12] != local && !(frame[12] == 0x88 && frame[13] == 0x8e);
}
