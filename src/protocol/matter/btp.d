// The Bluetooth transport protocol, which carries Matter's messages in segments over a pair of GATT characteristics.
module protocol.matter.btp;

version (matter):
version (ble):

import urt.endian : littleEndianToNative, nativeToEndian;
import urt.time;

import protocol.matter.channel : max_packet;

nothrow @nogc:


// Our side of a connection, which we always start. Bluetooth loses nothing, so an error is the end of it.
struct Btp
{
    // Only one segment is written at a time: written() must follow.
    alias WriteHandler = bool delegate(const(ubyte)[] segment) nothrow @nogc;

nothrow @nogc:
    @disable this(this);

    WriteHandler on_write;

    static ubyte[9] handshake(ushort att_mtu)
    {
        ubyte[9] request = [0x65, 0x6C, btp_version, 0, 0, 0, 0, 0, max_window];
        request[6 .. 8] = att_mtu.nativeToEndian!true;
        return request;
    }

    // Whether the peer took the last message. `message` must stay as it is until then.
    bool idle() const pure
        => _out.length == 0;

    bool send(const(ubyte)[] message, MonoTime now)
    {
        if (!_window || _out.length)
            return false;
        _out = message;
        _sent = 0;
        return pump(now);
    }

    bool written(MonoTime now)
    {
        _writing = false;
        return pump(now);
    }

    // False when the peer breaks the protocol. `message` is set when the segment completes one, until the next segment.
    bool receive(const(ubyte)[] segment, MonoTime now, out ubyte[] message)
    {
        if (!_window)
            return accept_handshake(segment, now);

        if (!segment.length)
            return false;
        const ubyte flags = segment[0];
        const size_t header = 2 + (flags & Flag.ack ? 1 : 0) + (flags & Flag.begin ? 2 : 0);
        if (flags & (Flag.handshake | Flag.management) || segment.length < header)
            return false;
        size_t at = 1;
        if (flags & Flag.ack)
        {
            // of the segments we sent, only those after this one are still on their way
            const ubyte after = cast(ubyte)(_tx_next - 1 - segment[at++]);
            if (after >= _unacknowledged)
                return false;
            _unacknowledged = after;
            _ack_deadline = now + ack_timeout;
        }
        if (segment[at++] != _rx_next)
            return false;
        ++_rx_next;
        if (_owed++ == 0)
            _ack_due = now + ack_delay;
        if (_owed > _window)
            return false;

        if (flags & (Flag.begin | Flag.continue_ | Flag.end))
        {
            if (((flags & Flag.begin) != 0) == _receiving)
                return false;
            if (flags & Flag.begin)
            {
                _length = segment[at .. at + 2][0 .. 2].littleEndianToNative!ushort;
                _received = 0;
                _receiving = true;
            }
            const(ubyte)[] data = segment[header .. $];
            if (_length > max_packet || data.length > _length - _received)
                return false;
            _in[_received .. _received + data.length] = data[];
            _received += data.length;
            if (flags & Flag.end)
            {
                if (_received != _length)
                    return false;
                _receiving = false;
                message = _in[0 .. _length];
            }
        }
        return pump(now);
    }

    // False when the peer has stopped acknowledging.
    bool tick(MonoTime now)
        => !(_unacknowledged && now >= _ack_deadline) && pump(now);

    // When tick() has something to do.
    bool next_deadline(out MonoTime when) const pure
    {
        if (_unacknowledged)
            when = _ack_deadline;
        // without room for it, the acknowledgement goes when the peer makes some
        if (_owed && !_writing && _unacknowledged < _window && (!_unacknowledged || _ack_due < when))
            when = _ack_due;
        return _unacknowledged || (_owed && !_writing);
    }

private:
    enum btp_version = 4;
    enum max_window = 6;
    enum max_segment = 244;
    enum min_segment = 6;               // the longest header, and a byte
    enum ack_delay = 2500.msecs;
    enum ack_timeout = 15.seconds;

    enum Flag : ubyte
    {
        begin = 0x01,
        continue_ = 0x02,
        end = 0x04,
        ack = 0x08,
        management = 0x20,
        handshake = 0x40,
    }

    const(ubyte)[] _out;
    size_t _sent;
    size_t _received;
    ushort _length;
    ushort _segment;
    ubyte _window;                      // 0 until the handshake
    ubyte _tx_next, _rx_next;
    ubyte _unacknowledged;              // by the peer
    ubyte _owed;                        // segments that we have not acknowledged
    bool _writing;
    bool _receiving;
    MonoTime _ack_due, _ack_deadline;
    ubyte[max_packet] _in = void;

    bool accept_handshake(const(ubyte)[] response, MonoTime now)
    {
        if (response.length < 6 || response[0] != 0x65 || response[1] != 0x6C || response[2] != btp_version || !response[5])
            return false;
        const ushort segment = response[3 .. 5][0 .. 2].littleEndianToNative!ushort;
        if (segment < min_segment)
            return false;
        _segment = segment < max_segment ? segment : max_segment;
        _window = response[5] < max_window ? response[5] : max_window;
        // the response counts as the peer's segment 0
        _rx_next = 1;
        _owed = 1;
        _ack_due = now + ack_delay;
        return true;
    }

    // Writes the next segment of the message, or an acknowledgement that cannot wait for one.
    bool pump(MonoTime now)
    {
        const uint room = _window - _unacknowledged;
        if (_writing || !room)
            return true;
        // the last place is for a segment that acknowledges, or both sides could wait for the other
        const bool data = _out.length && (room > 1 || _owed);
        if (!data && !(_owed && (now >= _ack_due || _owed + 1 >= _window)))
            return true;

        ubyte[max_segment] segment = void;
        size_t at = 1;
        ubyte flags;
        if (_owed)
        {
            flags = Flag.ack;
            segment[at++] = cast(ubyte)(_rx_next - 1);
            _owed = 0;
        }
        segment[at++] = _tx_next++;
        if (!_unacknowledged++)
            _ack_deadline = now + ack_timeout;
        if (data)
        {
            if (_sent)
                flags |= Flag.continue_;
            else
            {
                flags |= Flag.begin;
                segment[at .. at + 2][0 .. 2] = (cast(ushort)_out.length).nativeToEndian!true;
                at += 2;
            }
            size_t length = _out.length - _sent;
            if (length > _segment - at)
                length = _segment - at;
            segment[at .. at + length] = _out[_sent .. _sent + length];
            at += length;
            _sent += length;
            if (_sent == _out.length)
            {
                flags |= Flag.end;
                _out = null;
            }
        }
        segment[0] = flags;
        _writing = true;
        return on_write(segment[0 .. at]);
    }
}


unittest
{
    // the device's side: it collects our messages, and acknowledges when told to
    static struct Peer
    {
    nothrow @nogc:
        Btp link;
        ubyte[max_packet] message;
        size_t length, expected;
        uint segments, acks, longest;
        ubyte next, last_ack;
        bool complete;

        bool from_link(const(ubyte)[] s)
        {
            ++segments;
            if (s.length > longest)
                longest = cast(uint)s.length;
            size_t at = 1;
            if (s[0] & 8)
            {
                last_ack = s[at++];
                ++acks;
            }
            assert(s[at++] == next++);
            if (s[0] & 1)
            {
                assert(!(s[0] & 2));
                expected = s[at] | s[at + 1] << 8;
                at += 2;
                length = 0;
                complete = false;
            }
            else
                assert((s[0] & 2) || s.length == at);
            message[length .. length + s.length - at] = s[at .. $];
            length += s.length - at;
            if (s[0] & 4)
            {
                assert(length == expected);
                complete = true;
            }
            return true;
        }

        bool give(const(ubyte)[] segment, MonoTime now)
        {
            ubyte[] ignored;
            return link.receive(segment, now, ignored);
        }
    }

    const MonoTime now = MonoTime(1_000_000);
    static immutable ubyte[9] request = [0x65, 0x6C, 4, 0, 0, 0, 247, 0, 6];
    static immutable ubyte[6] response = [0x65, 0x6C, 4, 50, 0, 4];
    ubyte[600] text = void;
    foreach (i, ref b; text)
        b = cast(ubyte)(i * 7);
    MonoTime when;
    ubyte[] got;

    {
        Peer peer;
        peer.link.on_write = &peer.from_link;
        assert(Btp.handshake(247) == request);
        assert(!peer.link.send(text, now));
        assert(peer.give(response, now) && !peer.segments);
        assert(peer.link.next_deadline(when) && when == now + 2500.msecs);

        // the first segment acknowledges the handshake, and then the window of 4 fills up but for one place
        assert(peer.link.send(text, now) && !peer.link.send(text, now));
        foreach (_; 0 .. 8)
            assert(peer.link.written(now));
        assert(peer.segments == 3 && peer.acks == 1 && peer.last_ack == 0 && peer.longest == 50);
        assert(peer.link.next_deadline(when) && when == now + 15.seconds);

        // each acknowledgement makes room, and has to be acknowledged in turn
        ubyte device = 1;
        while (!peer.link.idle)
        {
            const ubyte[3] ack = [8, cast(ubyte)(peer.next - 1), device++];
            assert(peer.give(ack, now));
            foreach (_; 0 .. 8)
                assert(peer.link.written(now));
        }
        assert(peer.complete && peer.message[0 .. peer.length] == text);

        // an answer in two segments
        const ubyte[3] last = [8, cast(ubyte)(peer.next - 1), device++];
        assert(peer.give(last, now));
        const ubyte[7] first = [1, device++, 5, 0, 'h', 'e', 'l'];
        const ubyte[4] second = [2 | 4, device++, 'l', 'o'];
        uint before = peer.segments;
        assert(peer.link.receive(first, now, got) && !got && peer.segments == before);
        assert(peer.link.receive(second, now, got) && got == cast(const(ubyte)[])"hello");

        // the device has one place left, so it hears at once, and otherwise after a while
        assert(peer.segments == before + 1 && peer.last_ack == cast(ubyte)(device - 1) && peer.link.written(now));
        const ubyte[3] another = [8, cast(ubyte)(peer.next - 1), device++];
        assert(peer.give(another, now));
        before = peer.segments;
        assert(peer.link.next_deadline(when) && when == now + 2500.msecs);
        assert(peer.link.tick(when) && peer.segments == before + 1 && peer.last_ack == cast(ubyte)(device - 1));
        // and a device that never acknowledges is given up
        assert(!peer.link.tick(now + 60.seconds));
    }

    // what a device must not do
    static immutable ubyte[][8] wrong = [
        [],
        [4 | 1, 2, 1, 0, 'x'],                  // a number that is not the next
        [4 | 1, 0, 1, 0, 'x'],                  // the handshake's number again
        [8, 0, 1],                              // an acknowledgement of what we never sent
        [4 | 2, 1, 'x'],                        // the end of a message without its beginning
        [4 | 1, 1, 2, 0, 'x'],                  // a message shorter than its length
        [4 | 1, 1, 1, 0, 'x', 'y'],             // and a longer one
        [1, 1, 0xFF, 0xFF, 'x'],                // a message we have no room for
    ];
    foreach (segment; wrong)
    {
        Peer peer;
        peer.link.on_write = &peer.from_link;
        assert(peer.give(response, now) && !peer.give(segment, now));
    }
    static immutable ubyte[6][5] refused = [
        [0x65, 0x6C, 3, 50, 0, 4], [0x65, 0x6C, 4, 5, 0, 4], [0x65, 0x6C, 4, 50, 0, 0], [0x65, 0x6D, 4, 50, 0, 4], [0, 0x6C, 4, 50, 0, 4],
    ];
    foreach (ref r; refused)
    {
        Peer peer;
        assert(!peer.give(r, now) && !peer.give(r[0 .. 5], now));
    }

    // sequence numbers wrap, with many messages each way
    Peer peer;
    peer.link.on_write = &peer.from_link;
    assert(peer.give(response, now));
    ubyte device = 1;
    foreach (n; 0 .. 400)
    {
        assert(peer.link.send(text[0 .. 1 + n % 40], now) && peer.link.written(now) && peer.complete);
        const ubyte[6] reply = [1 | 4 | 8, cast(ubyte)(peer.next - 1), device++, 1, 0, cast(ubyte)n];
        assert(peer.link.receive(reply, now, got) && got.length == 1 && got[0] == cast(ubyte)n);
    }
}
