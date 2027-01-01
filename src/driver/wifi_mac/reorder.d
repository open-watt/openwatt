// Puts the frames of one block-acknowledgement session back in order.
module driver.wifi_mac.reorder;

import urt.time;

nothrow @nogc:

// Holds a caller's handles, each a frame. A frame that never arrives holds up the rest until skip().
struct ReorderWindow
{
nothrow @nogc:

    enum uint slots = 64;

    alias Release = void delegate(uint item) nothrow @nogc;

    bool active;
    ubyte held;
    MonoTime since;

    void open(uint size)
    {
        assert(!held, "close the window first");
        active = true;
        _started = false;
        _size = size && size < slots ? cast(ubyte)size : slots;
    }

    // Returns false for a frame that is late or repeated, which stays with the caller. A callback may close the window.
    bool offer(uint sequence, uint item, MonoTime now, scope Release release)
    {
        if (!_started)
        {
            _started = true;
            _head = cast(ushort)sequence;
        }
        const ahead = (sequence - _head) & 0xfff;
        if (ahead >= 0x800)
            return false;
        if (ahead >= _size)
        {
            const uint target = (sequence - _size + 1) & 0xfff;
            while (active && held && _head != target)
                step(release);
            if (!active)
                return false;
            _head = cast(ushort)target;
        }
        auto slot = &_items[sequence % slots];
        if (*slot)
            return false;
        *slot = item + 1;
        if (!held++ || _items[_head % slots])
            since = now;
        run(release);
        return true;
    }

    // Gives up on the frames before the first one held.
    void skip(MonoTime now, scope Release release)
    {
        while (held && !_items[_head % slots])
            _head = (_head + 1) & 0xfff;
        since = now;
        run(release);
    }

    void close(scope Release release)
    {
        active = false;
        while (held)
            step(release);
    }

private:
    bool _started;
    ubyte _size;
    ushort _head;
    uint[slots] _items;     // one above the handle, or zero for an empty place

    void run(scope Release release)
    {
        while (held && _items[_head % slots])
            step(release);
    }

    void step(scope Release release)
    {
        const item = _items[_head % slots];
        _items[_head % slots] = 0;
        _head = (_head + 1) & 0xfff;
        if (!item)
            return;
        --held;
        release(item - 1);
    }
}


unittest
{
    static struct Sink
    {
    nothrow @nogc:
        uint[256] seen;
        uint count;
        ReorderWindow* close_at;
        void take(uint item)
        {
            seen[count++] = item;
            if (close_at)
            {
                auto window = close_at;
                close_at = null;
                window.close(&take);
            }
        }
        const(uint)[] drain()
        {
            const n = count;
            count = 0;
            return seen[0 .. n];
        }
    }

    ReorderWindow window;
    Sink sink;
    const MonoTime now = getTime();
    bool offer(uint sequence)
        => window.offer(sequence & 0xfff, sequence + 1, now, &sink.take);

    // Zero is a handle like any other.
    window.open(8);
    assert(window.offer(1, 5, now, &sink.take) && window.offer(3, 0, now, &sink.take) && window.held == 1);
    assert(!window.offer(3, 0, now, &sink.take) && sink.drain() == [5]);
    assert(window.offer(2, 7, now, &sink.take) && sink.drain() == [7, 0] && !window.held);
    assert(window.offer(5, 0, now, &sink.take));
    window.close(&sink.take);
    assert(sink.drain() == [0] && !window.held);

    window.open(64);
    // Starts wherever the first frame says, and carries on across the end of the numbers.
    assert(offer(4094) && offer(4095));
    assert(sink.drain() == [4095, 4096]);
    assert(offer(4096) && sink.drain() == [4097]);

    // Out of order, repeated, late.
    window.close(&sink.take);
    window.open(8);
    assert(offer(10) && offer(12) && offer(13) && !offer(12) && !offer(10));
    assert(window.held == 2 && sink.drain() == [11]);
    assert(offer(11) && window.held == 0 && sink.drain() == [12, 13, 14]);

    // A frame that never comes is passed over in time, or when the window has to move.
    assert(offer(15) && offer(17) && !sink.count);
    window.skip(now, &sink.take);
    assert(sink.drain() == [16] && window.held == 1);
    window.skip(now, &sink.take);
    assert(sink.drain() == [18]);
    assert(offer(20) && offer(27) && sink.drain() == [21]);
    assert(offer(200) && sink.drain() == [28] && window.held == 1);
    assert(offer(193) && sink.drain() == [194]);
    window.close(&sink.take);
    assert(sink.drain() == [201] && !window.held && !window.active);

    // Whatever takes a frame may close the window under it.
    window.open(8);
    assert(offer(1) && offer(3) && offer(4) && sink.drain() == [2]);
    sink.close_at = &window;
    assert(offer(2) && sink.drain() == [3, 4, 5] && !window.held && !window.active);
}
