module driver.boards.routerboot.calibration;

version (HapAx2) version = WlanCalibration;
else version (HapAc2) version = WlanCalibration;
else version (unittest) version = WlanCalibration;
version (WlanCalibration):

nothrow @nogc:

size_t unpack_wlan(const(ubyte)[] src, ubyte[] dst)
{
    auto bits = WlanBits(src);
    size_t used;
    uint previous;
    while (bits.left())
    {
        uint distance;
        uint length = 1;
        if (bits.take(1))
        {
            if (!bits.left())
                return 0;
            if (!bits.take(1))
            {
                if (!previous)
                    return 0;
                distance = previous;
                length = bits.count(0, 1);
            }
            else
            {
                distance = bits.count(4, 0);
                if (distance > used)
                    return 0;
                if (distance)
                {
                    previous = distance;
                    length = bits.count(0, 2);
                }
                else
                {
                    // A zero second count ends the stream, regardless of any trailing bits.
                    length = bits.count(4, 12);
                    if (length == 12)
                        return used;
                }
            }
        }
        if (length > dst.length - used || (!distance && length > bits.left() / 8))
            return 0;
        foreach (i; 0 .. length)
        {
            dst[used] = distance ? dst[used - distance] : cast(ubyte)bits.take(8);
            ++used;
        }
    }
    return 0;
}

// LZO1X, given as a dictionary stream that the record's own stream carries on from.
size_t unpack_lzo(const(ubyte)[] dictionary, const(ubyte)[] record, ubyte[] dst)
{
    auto src = LzoSource(dictionary, record);
    size_t used;

    bool literals(size_t count)
    {
        if (count > dst.length - used)
            return false;
        foreach (ref b; dst[used .. used + count])
            b = cast(ubyte)src.next();
        used += count;
        return !src.ended;
    }

    bool repeat(size_t distance, size_t count)
    {
        if (distance > used || count > dst.length - used)
            return false;
        foreach (i; used .. used + count)
            dst[i] = dst[i - distance];
        used += count;
        return true;
    }

    // How many literals went before this instruction, where 4 stands for a long run.
    uint before;
    uint code = src.next();
    if (code > 17)
    {
        const count = code - 17;
        if (!literals(count))
            return 0;
        before = count < 4 ? count : 4;
        code = src.next();
    }
    while (!src.ended)
    {
        size_t distance, count;
        uint after = code & 3;
        if (code >= 64)
        {
            count = (code >> 5) + 1;
            distance = (src.next() << 3) + (code >> 2 & 7) + 1;
        }
        else if (code >= 16)
        {
            const near = code >= 32;
            const mask = near ? 31 : 7;
            count = (code & mask ? code & mask : src.extended(mask)) + 2;
            const low = src.next(), pair = low | src.next() << 8;
            after = pair & 3;
            distance = pair >> 2;
            if (near)
                ++distance;
            else
            {
                distance += (code & 8) << 11;
                if (!distance)
                    return src.ended || count != 3 ? 0 : used;
                distance += 0x4000;
            }
        }
        else if (!before)
        {
            if (!literals((code ? code : src.extended(15)) + 3))
                return 0;
            before = 4;
            code = src.next();
            continue;
        }
        else
        {
            count = before == 4 ? 3 : 2;
            distance = (code >> 2) + (src.next() << 2) + (before == 4 ? 2049 : 1);
        }
        if (src.ended || !repeat(distance, count) || !literals(after))
            return 0;
        before = after;
        code = src.next();
    }
    return 0;
}

size_t unpack_runs(const(ubyte)[] src, ubyte[] dst)
{
    size_t used;
    // The ax2 record includes a trailing byte that does not form a run.
    while (src.length >= 2)
    {
        immutable run = cast(int)cast(byte)src[0];
        immutable count = cast(size_t)(run < 0 ? -run : run);
        immutable consume = run < 0 ? count : 1;
        if (consume > src.length - 1)
            return 0;
        if (count > dst.length - used)
            return 0;
        src = src[1 .. $];
        if (run < 0)
            dst[used .. used + count] = src[0 .. count];
        else
            dst[used .. used + count] = src[0];
        used += count;
        src = src[consume .. $];
    }
    return used;
}

private:

struct LzoSource
{
nothrow @nogc:
    const(ubyte)[] first, second;
    bool ended;

    uint next()
    {
        if (!first.length)
        {
            first = second;
            second = null;
        }
        if (!first.length)
        {
            ended = true;
            return 0;
        }
        const b = first[0];
        first = first[1 .. $];
        return b;
    }

    size_t extended(size_t base)
    {
        size_t count = base;
        while (!ended)
        {
            const b = next();
            if (b)
                return count + b;
            count += 255;
        }
        return 0;
    }
}

// RouterBOOT packs bits low first, but puts the high bit of each literal first.
struct WlanBits
{
nothrow @nogc:
    const(ubyte)[] data;
    size_t pos;

    size_t left() const => data.length * 8 - pos;

    uint take(uint width)
    {
        if (width > left())
            return uint.max;
        uint value;
        foreach (i; 0 .. width)
        {
            value = (value << 1) | ((data[pos / 8] >> (pos % 8)) & 1);
            ++pos;
        }
        return value;
    }

    uint count(uint width, uint base)
    {
        // A leading one skips the current range and doubles its size.
        while (width <= 17 && left())
        {
            if (!take(1))
            {
                immutable tail = take(width);
                return tail == uint.max ? uint.max : base + tail;
            }
            base += 1u << width;
            ++width;
        }
        return uint.max;
    }
}

unittest
{
    static immutable ubyte[] overlap = [4, 135, 201, 0, 0];
    static immutable ubyte[] literals = [3, 8, 0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 51, 0];
    static immutable ubyte[] truncated = [4, 7];
    static immutable ubyte[] underflow = [67, 3, 0];
    static immutable ubyte[] no_history = [25, 0];
    static immutable ubyte[] overflow = [4, 135, 99, 0, 0];
    static immutable ubyte[] short_run = [254, 1];
    static immutable ubyte[] large_run = [13, 1];
    static immutable ubyte[] mixed = [254, 1, 2, 3, 4];
    static immutable ubyte[] tail = [3, 5, 0xff];
    ubyte[13] buf;
    assert(unpack_wlan(overlap, buf[]) == 5 && buf[0 .. 5] == [65, 65, 65, 65, 65]);
    assert(unpack_wlan(literals, buf[]) == 13);
    foreach (i, b; buf)
        assert(b == i);
    assert(!unpack_wlan(literals[0 .. 14], buf[]));
    assert(!unpack_wlan(truncated, buf[]));
    assert(!unpack_wlan(underflow, buf[]));
    assert(!unpack_wlan(no_history, buf[]));
    assert(!unpack_wlan(overflow, buf[0 .. 5]));
    assert(!unpack_runs(short_run, buf[]));
    assert(!unpack_runs(large_run, buf[0 .. 12]));
    assert(unpack_runs(tail, buf[]) == 3);
    assert(!unpack_runs(tail[2 .. $], buf[]));
    assert(unpack_runs(mixed, buf[]) == 5 && buf[0 .. 5] == [1, 2, 4, 4, 4]);
}

unittest
{
    // Four or five single literals put the end marker on a byte boundary or one bit past it.
    static immutable ubyte[] aligned = [0, 1, 1, 6, 50, 0, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255];
    static immutable ubyte[] unaligned = [0, 1, 1, 6, 2, 116, 0, 254, 255, 255, 255];
    ubyte[20] buf;
    assert(unpack_wlan(aligned[0 .. 6], buf[]) == 4);
    assert(unpack_wlan(unaligned, buf[]) == 5);
    assert(unpack_wlan(aligned[0 .. 10], buf[]) == 4);
    assert(unpack_wlan(aligned, buf[]) == 4);
    assert(!unpack_wlan(unaligned[0 .. 7], buf[]));
    assert(!unpack_wlan(aligned[0 .. 5], buf[]));
}

unittest
{
    // Three literals, a five byte repeat of them and one literal, then the end mark.
    static immutable ubyte[] lzo = [20, 1, 2, 3, 0x89, 0, 7, 17, 0, 0];
    ubyte[16] room;
    foreach (split; 0 .. lzo.length + 1)
    {
        assert(unpack_lzo(lzo[0 .. split], lzo[split .. $], room[]) == 9);
        assert(room[0 .. 9] == [1, 2, 3, 1, 2, 3, 1, 2, 7]);
        if (split < lzo.length)
            assert(!unpack_lzo(null, lzo[0 .. split], room[]));
    }
    foreach (size; 0 .. 9)
        assert(!unpack_lzo(null, lzo, room[0 .. size]));
    static immutable ubyte[] too_far = [20, 1, 2, 3, 0x8c, 0, 17, 0, 0];
    assert(!unpack_lzo(null, too_far, room[]));
    static immutable ubyte[] bad_end = [20, 1, 2, 3, 18, 0, 0];
    assert(!unpack_lzo(null, bad_end, room[]));
}
