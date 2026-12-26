module router.iface.sixlowpan;

version (sixlowpan):

import urt.endian;
import urt.time;
import urt.util : min;

import router.iface.packet;

nothrow @nogc:


// an IPv6 datagram crossing a 6LoWPAN link
struct LowpanFrame
{
    enum Type = PacketType._6lowpan;

    bool secured;       // the link authenticated it
}

enum ushort lowpan_mtu = 1280;

// the /64 prefixes a network shares, so that its headers can leave them out
struct LowpanContexts
{
    ubyte[8][16] prefix;
    ushort valid;
}

// Writes the next link frame of a datagram into the room given, and moves offset past what it carries: the datagram is
// done when that is all of it. Returns the frame's length, or zero, with offset unmoved, for what cannot be carried or a
// frame with no room to carry more of it.
// src and dst are the link addresses in display order, short (2 bytes) or extended (8 bytes)
size_t lowpan_frame(const(ubyte)[] datagram, ref size_t offset, ubyte[] frame, const(ubyte)[] src, const(ubyte)[] dst, ref const LowpanContexts contexts, ushort tag, size_t stride = 0)
{
    size_t size = datagram.length, start = offset, compressed;
    if (size < ip_header || size > size_mask)
        return 0;
    ubyte[max_compressed] header = void;
    if (offset == 0)
        compressed = compress(datagram, src, dst, contexts, header, start);

    size_t length, end = size;
    if (offset || compressed + size - start > frame.length)
    {
        length = offset ? fragment_next : fragment_first;
        if (frame.length < length + compressed)
            return 0;
        // what a fragment covers, its headers counted at full size, comes in eights until the last
        size_t room = frame.length - length - compressed;
        if (size - start > room)
            end = start + (room & ~size_t(7));
        // Selective retries address fixed ranges of the expanded datagram.
        if (stride)
        {
            if ((stride & 7) || offset % stride || stride > size_mask || end < min(size, offset + stride))
                return 0;
            end = min(size, offset + stride);
            if (end < start)
                return 0;
        }
        if (end == offset)
            return 0;
        frame[0 .. 2] = nativeToBigEndian(cast(ushort)((offset ? 0xE000 : 0xC000) | size));
        frame[2 .. 4] = tag.nativeToBigEndian;
        if (offset)
            frame[4] = cast(ubyte)(offset >> 3);
    }
    frame[length .. length + compressed] = header[0 .. compressed];
    length += compressed;
    size_t total = length + end - start;
    frame[length .. total] = datagram[start .. end];
    offset = end;
    return total;
}

// Rebuilds datagrams. While receive leaves one unfinished, the link calls expire at the time that it returns.
struct LowpanReceiver
{
nothrow @nogc:

    // Takes a link frame's payload and returns the datagram it completes, or null.
    Packet* receive(const(ubyte)[] payload, const(ubyte)[] src, const(ubyte)[] dst, ref const LowpanContexts contexts,
                    size_t stride = 0, ubyte* missing = null)
    {
        if (missing)
            *missing = 0;
        Key key;
        if (payload.length >= fragment_first && (payload[0] & 0xD8) == 0xC0)
        {
            key.src[0 .. src.length] = src[];
            key.dst[0 .. dst.length] = dst[];
            key.src_length = cast(ubyte)src.length;
            key.dst_length = cast(ubyte)dst.length;
            key.size = payload[0 .. 2].bigEndianToNative!ushort & size_mask;
            key.tag = payload[2 .. 4].bigEndianToNative!ushort;
            if (payload[0] & 0x20)
            {
                if (payload.length <= fragment_next || !payload[4])
                    return null;
                if (stride && missing)
                    return piece(key, payload[4] << 3, null, payload[fragment_next .. $], stride, missing);
                return next_fragment(payload[fragment_next .. $], payload[4] << 3, key);
            }
            payload = payload[fragment_first .. $];
        }

        ubyte[max_expanded] header = void;
        size_t used;
        size_t have = expand(payload, src, dst, contexts, header, used, key.size);
        if (have == 0)
            return null;
        payload = payload[used .. $];
        size_t end = have + payload.length, size = key.size ? key.size : end;
        if (!is_boundary(end, size))
            return null;

        if (key.size && stride && missing)
            return piece(key, 0, header[0 .. have], payload, stride, missing);

        Slot* slot;
        if (end < size)
        {
            slot = &_slots[0];
            foreach (ref s; _slots)
            {
                if (s.packet && s.key == key)
                {
                    if (!s.pieces && s.has(0, end))
                        return null;
                    slot = &s;
                    break;
                }
                if (slot.packet && (!s.packet || s.due.ticks < slot.due.ticks))
                    slot = &s;
            }
            slot.drop();
        }
        Packet* p = alloc_packet!LowpanFrame(size);
        if (!p)
            return null;
        ubyte[] bytes = cast(ubyte[])p.payload;
        bytes[0 .. have] = header[0 .. have];
        bytes[have .. end] = payload[];
        if (!slot)
            return p;
        slot.packet = p;
        slot.due = getTime() + 60.seconds;
        slot.key = key;
        slot.ends = 0;
        slot.extend(end);
        return null;
    }

    // A link may request retransmission of a damaged tail only when it
    // matches an open reassembly. Never feed unchecked bytes to receive().
    ubyte missing_tail(const(ubyte)[] payload, const(ubyte)[] src, const(ubyte)[] dst, MonoTime now) const
    {
        if (payload.length <= fragment_next || (payload[0] & 0xF8) != 0xE0)
            return 0;
        ushort size = payload[0 .. 2].bigEndianToNative!ushort & size_mask;
        ushort tag = payload[2 .. 4].bigEndianToNative!ushort;
        size_t offset = payload[4] << 3;
        if (offset + payload.length - fragment_next != size)
            return 0;
        foreach (ref slot; _slots)
        {
            const key = slot.key;
            if (slot.packet && now < slot.due && slot.pieces && offset && !(offset % slot.stride) &&
                size - offset <= slot.stride && key.size == size &&
                key.tag == tag && key.src[0 .. key.src_length] == src && key.dst[0 .. key.dst_length] == dst)
            {
                auto last = 1 << (offset / slot.stride);
                if (!(slot.pieces & last))
                    return cast(ubyte)((2 * last - 1) & ~slot.pieces);
            }
        }
        return 0;
    }

    // Drops what has waited a minute for the rest of it, and returns when to call again, or MonoTime() for nothing waiting.
    MonoTime expire(MonoTime now)
    {
        ulong next;
        foreach (ref s; _slots)
        {
            if (!s.packet)
                continue;
            ulong due = s.due.ticks;
            if (due <= now.ticks)
                s.drop();
            else if (!next || due < next)
                next = due;
        }
        return MonoTime(next);
    }

    void reset()
    {
        foreach (ref s; _slots)
            s.drop();
    }

private:
    // what tells one datagram's fragments from another's (RFC 4944 5.3)
    struct Key
    {
        ubyte[8] src, dst;
        ubyte src_length, dst_length;
        ushort size, tag;
    }

    struct Slot
    {
    nothrow @nogc:
        Packet* packet;
        MonoTime due;           // when it is given up
        Key key;
        ushort received;
        ushort stride;
        ubyte pieces;
        uint[(size_mask >> 3) / 32 + 1] ends;   // where each fragment so far ended, a bit for every eight bytes

        void extend(size_t end)
        {
            received = cast(ushort)end;
            ends[end >> 8] |= 1 << (end >> 3 & 31);
        }

        // whether a fragment before received was exactly this one, rather than one that overlaps it
        bool has(size_t offset, size_t end) const
        {
            if (offset && !ended(offset))
                return false;
            do
                offset += 8;
            while (!ended(offset));
            return offset == end;
        }

        void drop()
        {
            packet_free(packet);
            packet = null;
            pieces = 0;
        }

    private:
        bool ended(size_t at) const
            => (ends[at >> 8] >> (at >> 3 & 31) & 1) != 0;
    }

    Slot[2] _slots;

    // A fixed stride lets any piece open a reassembly, even if FRAG1
    // was lost. Never publish the buffer until every range is present.
    Packet* piece(ref const Key key, size_t offset, const(ubyte)[] header, const(ubyte)[] body,
                  size_t stride, ubyte* missing)
    {
        if (key.size < ip_header || key.size > lowpan_mtu || stride > size_mask ||
            (stride & 7) || offset >= key.size || offset % stride ||
            header.length + body.length != min(stride, size_t(key.size) - offset))
            return null;
        auto count = (key.size + stride - 1) / stride;
        if (count > 8)
            return null;
        auto now = getTime();
        Slot* slot = &_slots[0];
        foreach (ref s; _slots)
        {
            if (s.packet && now >= s.due)
                s.drop();
            if (s.packet && s.key == key)
            {
                if (!s.pieces || s.stride != stride)
                    return null;
                slot = &s;
                break;
            }
            if (slot.packet && (!s.packet || s.due.ticks < slot.due.ticks))
                slot = &s;
        }
        if (!slot.packet || slot.key != key)
        {
            slot.drop();
            slot.packet = alloc_packet!LowpanFrame(key.size);
            if (!slot.packet)
                return null;
            slot.key = key;
            slot.due = now + 60.seconds;
            slot.stride = cast(ushort)stride;
        }
        auto bit = 1 << (offset / stride);
        if (!(slot.pieces & bit))
        {
            auto bytes = cast(ubyte[])slot.packet.payload;
            bytes[offset .. offset + header.length] = header[];
            offset += header.length;
            bytes[offset .. offset + body.length] = body[];
            slot.pieces |= bit;
        }
        *missing = cast(ubyte)(((1 << count) - 1) & ~slot.pieces);
        if (*missing)
            return null;
        Packet* complete = slot.packet;
        slot.packet = null;
        slot.pieces = 0;
        return complete;
    }

    // only a datagram's last fragment may end between eights
    static bool is_boundary(size_t end, size_t size)
        => end == size || (end < size && !(end & 7));

    // A link retries in order, so a gap is a loss, and an overlap is another datagram's.
    Packet* next_fragment(const(ubyte)[] payload, size_t offset, ref const Key key)
    {
        foreach (ref s; _slots)
        {
            if (!s.packet || s.pieces || s.key != key)
                continue;
            size_t end = offset + payload.length;
            if (offset < s.received && s.has(offset, end))
                return null;
            if (offset != s.received || !is_boundary(end, key.size))
            {
                s.drop();
                return null;
            }
            Packet* p = s.packet;
            (cast(ubyte[])p.payload)[offset .. end] = payload[];
            if (end < key.size)
            {
                s.extend(end);
                return null;
            }
            s.packet = null;
            return p;
        }
        return null;
    }
}

void lowpan_link_iid(ref ubyte[8] iid, const(ubyte)[] link) pure
{
    if (link.length == 8)
    {
        iid = link[0 .. 8];
        iid[0] ^= 0x02;
        return;
    }
    iid[0 .. 6] = short_iid;
    iid[6 .. 8] = link[0 .. 2];
}


private:

enum size_t ip_header = 40;
enum size_t max_expanded = ip_header + 8;
enum size_t max_compressed = 48;    // every field a compressed header can hold, carried in full
enum size_t fragment_first = 4;
enum size_t fragment_next = 5;
enum ushort size_mask = 0x7FF;

immutable ubyte[8] link_local = [0xFE, 0x80, 0, 0, 0, 0, 0, 0];
immutable ubyte[6] short_iid = [0, 0, 0, 0xFF, 0xFE, 0];
immutable ubyte[4] hop_limits = [0, 1, 64, 255];

// how much of an address follows, by its RFC 6282 mode: all of it, its IID, a short IID, nothing
immutable ubyte[4] inline_length = [16, 8, 2, 0];

// RFC 6282. Sends the common forms, and carries the rest in full.
size_t compress(const(ubyte)[] datagram, const(ubyte)[] src, const(ubyte)[] dst, ref const LowpanContexts contexts, ref ubyte[max_compressed] header, out size_t consumed) pure
{
    size_t n = 2;
    void put(const(ubyte)[] bytes)
    {
        header[n .. n + bytes.length] = bytes[];
        n += bytes.length;
    }

    const(ubyte)[] from = datagram[8 .. 24], to = datagram[24 .. 40];
    uint ids;
    uint from_mode = address_mode(from, src, contexts, ids);
    ids <<= 4;
    uint to_mode;
    if (to[0] != 0xFF)
        to_mode = address_mode(to, dst, contexts, ids);
    else
    {
        to_mode = 8;
        if (to[1] == 0x02 && is_zero(to[2 .. 15]))
        {
            to_mode = 8 | 3;
            to = to[15 .. 16];
        }
    }
    if (is_zero(from))
        from_mode = 4;

    ubyte first = 0x60;
    header[1] = cast(ubyte)(from_mode << 4 | to_mode);
    if (ids)
    {
        header[1] |= 0x80;
        header[n++] = cast(ubyte)ids;
    }

    uint word = datagram[0 .. 4].bigEndianToNative!uint;
    if (word << 4 == 0)
        first |= 3 << 3;
    else
    {
        uint traffic_class = word >> 20 & 0xFF;
        header[n .. n + 4] = nativeToBigEndian(((traffic_class << 6 | traffic_class >> 2) & 0xFF) << 24 | (word & 0xFFFFF));
        n += 4;
    }

    bool udp = datagram[6] == 17 && datagram.length >= max_expanded;
    if (udp)
        first |= 4;
    else
        header[n++] = datagram[6];

    uint limit = 3;
    while (limit && hop_limits[limit] != datagram[7])
        --limit;
    first |= limit;
    if (!limit)
        header[n++] = datagram[7];

    if (from_mode != 4)
        put(from[$ - inline_length[from_mode & 3] .. $]);
    put(to_mode & 8 ? to : to[$ - inline_length[to_mode & 3] .. $]);

    consumed = ip_header;
    if (udp)
    {
        header[n++] = 0xF0;
        put(datagram[ip_header .. ip_header + 4]);
        put(datagram[ip_header + 6 .. ip_header + 8]);
        consumed = max_expanded;
    }
    header[0] = first;
    return n;
}

// the mode bits an address compresses to, 4 being the use of a context, whose number goes into ids
uint address_mode(const(ubyte)[] address, const(ubyte)[] link, ref const LowpanContexts contexts, ref uint ids) pure
{
    uint context;
    if (address[0 .. 8] != link_local[])
    {
        uint i;
        while (!(contexts.valid >> i & 1) || address[0 .. 8] != contexts.prefix[i][])
        {
            if (++i == contexts.prefix.length)
                return 0;
        }
        ids |= i;
        context = 4;
    }
    ubyte[8] iid = void;
    lowpan_link_iid(iid, link);
    if (address[8 .. 16] == iid[])
        return context | 3;
    return context | (address[8 .. 14] == short_iid[] ? 2 : 1);
}

bool is_zero(const(ubyte)[] bytes) pure
{
    foreach (b; bytes)
        if (b)
            return false;
    return true;
}

// size is the whole datagram's where a fragment told it, or zero; returns how much of the header it wrote
size_t expand(const(ubyte)[] frame, const(ubyte)[] src, const(ubyte)[] dst, ref const LowpanContexts contexts, ref ubyte[max_expanded] header, out size_t used, size_t size) pure
{
    // padded, so that a frame cut short reads as zeros and is refused once at the end
    ubyte[max_compressed] fields = 0;
    size_t length = min(frame.length, fields.length);
    fields[0 .. length] = frame[0 .. length];
    const(ubyte)* p = &fields[2];
    uint first = fields[0], second = fields[1];
    if (first >> 5 != 3)
        return 0;
    header = 0;
    uint ids = second & 0x80 ? *p++ : 0;

    uint elided = first >> 3 & 3, flow;
    ubyte traffic_class = elided != 3 ? *p : 0;
    if (elided == 1)
        traffic_class &= 0xC0;
    if (!(elided & 1))
        ++p;
    if (elided < 2)
    {
        flow = (p[0] & 0x0F) << 16 | p[1] << 8 | p[2];
        p += 3;
    }
    header[0 .. 4] = nativeToBigEndian(6 << 28 | ((traffic_class << 2 | traffic_class >> 6) & 0xFF) << 20 | flow);

    bool udp = (first & 4) != 0;
    header[6] = udp ? 17 : *p++;
    header[7] = first & 3 ? hop_limits[first & 3] : *p++;

    if (!expand_address(header[8 .. 24], second >> 4 & 7, ids >> 4, src, contexts, p))
        return 0;
    ubyte[] to = header[24 .. 40];
    if (!(second & 8))
    {
        if ((second & 7) == 4 || !expand_address(to, second & 7, ids & 15, dst, contexts, p))
            return 0;
    }
    else if ((second & 7) == 0)
    {
        to[] = p[0 .. 16];
        p += 16;
    }
    else
    {
        to[0] = 0xFF;
        to[1] = (second & 7) == 3 ? 0x02 : *p++;
        size_t tail;
        if (second & 4)
        {
            if (second & 3 || !(contexts.valid >> (ids & 15) & 1))
                return 0;
            to[2] = *p++;
            to[3] = 64;
            to[4 .. 12] = contexts.prefix[ids & 15];
            tail = 4;
        }
        else
            tail = 7 - (second & 3) * 2;
        to[$ - tail .. $] = p[0 .. tail];
        p += tail;
    }

    size_t have = ip_header;
    if (udp)
    {
        // TODO: extension headers (RFC 6282 4.2), which Thread's wider multicast arrives in
        uint ports = *p++;
        if ((ports & 0xFC) != 0xF0)
            return 0;
        ubyte[] u = header[ip_header .. $];
        if ((ports & 3) == 3)
        {
            u[0] = u[2] = 0xF0;
            u[1] = 0xB0 | *p >> 4;
            u[3] = 0xB0 | (*p++ & 0x0F);
        }
        else
        {
            u[0] = ports & 2 ? 0xF0 : *p++;
            u[1] = *p++;
            u[2] = ports & 1 ? 0xF0 : *p++;
            u[3] = *p++;
        }
        u[6 .. 8] = p[0 .. 2];
        p += 2;
        have = max_expanded;
    }

    used = p - fields.ptr;
    if (used > frame.length)
        return 0;
    if (size == 0)
        size = have + frame.length - used;
    if (size < have)
        return 0;
    header[4 .. 6] = nativeToBigEndian(cast(ushort)(size - ip_header));
    if (udp)
        header[44 .. 46] = header[4 .. 6];
    return have;
}

bool expand_address(ubyte[] address, uint mode, uint id, const(ubyte)[] link, ref const LowpanContexts contexts, ref const(ubyte)* p) pure
{
    if (mode == 4)
        return true;
    if (mode)
    {
        if (mode & 4 && !(contexts.valid >> id & 1))
            return false;
        address[0 .. 8] = mode & 4 ? contexts.prefix[id][] : link_local[];
        ubyte[8] iid = void;
        lowpan_link_iid(iid, (mode & 3) == 3 ? link : p[0 .. 2]);
        address[8 .. 16] = iid[];
    }
    size_t length = inline_length[mode & 3];
    if (length > 2)
        address[$ - length .. $] = p[0 .. length];
    p += length;
    return true;
}


unittest
{
    static immutable ubyte[8] ext_a = [0x02, 0x11, 0x22, 0xFF, 0xFE, 0x33, 0x44, 0x55];
    static immutable ubyte[8] ext_b = [0x02, 0x11, 0x22, 0xFF, 0xFE, 0x33, 0x44, 0x66];
    static immutable ubyte[2] short_a = [0x04, 0x00], short_b = [0x04, 0x01];
    LowpanContexts contexts;
    contexts.prefix[3] = [0xFD, 0x00, 0x0D, 0xB8, 0, 0, 0, 0];
    contexts.valid = 1 << 3;

    static void put(ubyte[] to, scope const(ubyte)[] bytes...)
    {
        to[] = bytes[];
    }

    static void address(ubyte[] to, const(ubyte)[] prefix, const(ubyte)[] link)
    {
        ubyte[8] iid;
        lowpan_link_iid(iid, link);
        to[0 .. 8] = prefix[];
        to[8 .. 16] = iid[];
    }

    ubyte[80] datagram;
    foreach (i, ref b; datagram)
        b = cast(ubyte)i;
    put(datagram[0 .. 8], 0x60, 0, 0, 0, 0, 40, 58, 64);

    // compresses to the expected length, back to the same datagram, and is refused wherever it is cut
    void check(const(ubyte)[] src, const(ubyte)[] dst, size_t length, const(ubyte)[] start = null)
    {
        ubyte[max_compressed + 40] frame;
        size_t consumed, used;
        size_t n = compress(datagram[], src, dst, contexts, frame[0 .. max_compressed], consumed);
        assert(n == length && frame[0 .. start.length] == start[]);
        size_t end = n + datagram.length - consumed;
        frame[n .. end] = datagram[consumed .. $];
        ubyte[max_expanded] header;
        assert(expand(frame[0 .. end], src, dst, contexts, header, used, 0) == consumed && used == n);
        assert(header[0 .. consumed] == datagram[0 .. consumed]);
        assert(expand(frame[0 .. n], src, dst, contexts, header, used, datagram.length) == consumed);
        assert(header[0 .. consumed] == datagram[0 .. consumed]);
        foreach (cut; 0 .. n)
            assert(expand(frame[0 .. cut], src, dst, contexts, header, used, datagram.length) == 0);
    }

    address(datagram[8 .. 24], link_local[], ext_a[]);
    address(datagram[24 .. 40], link_local[], ext_b[]);
    static immutable ubyte[3] echo = [0x7A, 0x33, 58];
    check(ext_a[], ext_b[], 3, echo[]);
    check(short_a[], short_b[], 3 + 16);

    address(datagram[8 .. 24], contexts.prefix[3][], short_a[]);
    address(datagram[24 .. 40], contexts.prefix[3][], short_b[]);
    static immutable ubyte[4] shared_prefix = [0x7A, 0xF7, 0x33, 58];
    check(short_a[], short_b[], 4, shared_prefix[]);
    check(ext_a[], ext_b[], 4 + 4);
    datagram[6] = 17;
    put(datagram[44 .. 46], 0, 40);
    check(short_a[], short_b[], 3 + 7);

    put(datagram[0 .. 4], 0x6B, 0x81, 0x23, 0x45);
    datagram[7] = 17;
    datagram[8] = 0x20;
    datagram[24] = 0x20;
    check(short_a[], short_b[], 2 + 4 + 1 + 32 + 7);

    datagram[6] = 58;
    datagram[8 .. 24] = 0;
    put(datagram[24 .. 40], 0xFF, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1);
    check(ext_a[], ext_b[], 2 + 4 + 2 + 1);
    datagram[25] = 0x03;
    check(ext_a[], ext_b[], 2 + 4 + 2 + 16);

    // forms other stacks send: a flow label or a traffic class alone, short multicast, elided ports
    void read(const(ubyte)[] frame, const(ubyte)[] ip, const(ubyte)[] to, const(ubyte)[] ports = null)
    {
        ubyte[max_expanded] header;
        size_t used;
        assert(expand(frame, ext_a[], ext_b[], contexts, header, used, 0) == ip_header + (ports ? 8 : 0) && used == frame.length);
        assert(header[0 .. ip.length] == ip[] && header[24 .. 40] == to[] && header[40 .. 40 + ports.length] == ports[]);
    }
    static immutable ubyte[16] realm = [0xFF, 0x03, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x12, 0x34, 0x56];
    static immutable ubyte[16] site = [0xFF, 0x05, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5];
    static immutable ubyte[16] prefix_based = [0xFF, 0x33, 0, 64, 0xFD, 0, 0x0D, 0xB8, 0, 0, 0, 0, 0, 0, 0, 1];
    static immutable ubyte[11] flow_only = [0x6A, 0x3A, 0x41, 0x23, 0x45, 58, 0x03, 0x12, 0x34, 0x56, 0];
    static immutable ubyte[4] flow_word = [0x60, 0x11, 0x23, 0x45];
    read(flow_only[0 .. 10], flow_word[], realm[]);
    static immutable ubyte[10] class_only = [0x72, 0x39, 0x2E, 58, 0x05, 1, 2, 3, 4, 5];
    static immutable ubyte[4] class_word = [0x6B, 0x80, 0, 0];
    read(class_only[], class_word[], site[]);
    static immutable ubyte[10] from_prefix = [0x7A, 0xBC, 0x03, 58, 0x33, 0, 0, 0, 0, 1];
    read(from_prefix[], null, prefix_based[]);
    static immutable ubyte[13] both_ports = [0x7E, 0x3A, 0x03, 0x12, 0x34, 0x56, 0xF3, 0x12, 0xAB, 0xCD, 0, 0, 0];
    static immutable ubyte[8] both = [0xF0, 0xB1, 0xF0, 0xB2, 0, 8, 0xAB, 0xCD];
    read(both_ports[0 .. 10], null, realm[], both[]);
    static immutable ubyte[12] dst_port = [0x7E, 0x3A, 0x03, 0x12, 0x34, 0x56, 0xF1, 0x4D, 0x4C, 0x99, 0xAB, 0xCD];
    static immutable ubyte[8] dst_only = [0x4D, 0x4C, 0xF0, 0x99, 0, 8, 0xAB, 0xCD];
    read(dst_port[], null, realm[], dst_only[]);
}

unittest
{
    static immutable ubyte[2] src = [0x04, 0x01], dst = [0x04, 0x00];
    enum room = 100;

    static struct Link
    {
        ubyte[room + 8][16] frames;
        ubyte[16] lengths;
        uint count;
    }

    LowpanContexts contexts;
    LowpanReceiver receiver;
    ushort tag = 0xFFFF;
    ubyte[lowpan_mtu] datagram;
    foreach (i, ref b; datagram)
        b = cast(ubyte)(i * 7);
    datagram[0 .. 4] = 0;
    datagram[0] = 0x60;
    datagram[6] = 58;

    Packet* deliver(ref const Link link, uint i)
        => receiver.receive(link.frames[i][0 .. link.lengths[i]], src[], dst[], contexts);

    bool held()
        => receiver._slots[0].packet || receiver._slots[1].packet;

    void send(ref Link link, size_t length)
    {
        datagram[4 .. 6] = nativeToBigEndian(cast(ushort)(length - ip_header));
        size_t offset;
        do
        {
            size_t n = lowpan_frame(datagram[0 .. length], offset, link.frames[link.count][0 .. room], src[], dst[], contexts, tag);
            assert(n && offset <= length);
            link.lengths[link.count++] = cast(ubyte)n;
        }
        while (offset < length);
        ++tag;
    }

    // either side of one frame, of two, and the largest there is
    static immutable ushort[6] sizes = [40, 104, 105, 192, 200, lowpan_mtu];
    foreach (size; sizes)
    {
        Link link;
        send(link, size);
        assert((link.count == 1) == (size <= 104));
        foreach (i; 0 .. link.count)
        {
            Packet* p = deliver(link, i);
            assert((p !is null) == (i == link.count - 1));
            if (!p)
                continue;
            assert(cast(const(ubyte)[])p.data == datagram[0 .. size]);
            packet_free(p);
        }
    }

    // a repeated fragment is ignored, whichever it is, and a lost one loses the datagram
    Link link;
    send(link, 400);
    foreach (i; 0 .. link.count)
    {
        Packet* p = deliver(link, i);
        assert((p !is null) == (i == link.count - 1));
        packet_free(p);
        if (!p)
            foreach (repeat; 0 .. i + 1)
                assert(!deliver(link, repeat) && held());
    }
    assert(!deliver(link, 0) && !deliver(link, 2) && !held() && !deliver(link, 1));

    // one that overlaps what came before drops the datagram: starting inside a fragment, or ending short or past it
    static immutable byte[2][3] overlaps = [[-1, 0], [0, -8], [0, 8]];
    foreach (ref o; overlaps)
    {
        assert(!deliver(link, 0) && !deliver(link, 1) && !deliver(link, 2) && held());
        Link other = link;
        other.frames[1][4] += o[0];
        other.lengths[1] += o[1];
        assert(!deliver(other, 1) && !held());
    }
    // a first fragment that differs starts the datagram afresh
    ubyte[room - 8] shorter;
    size_t start;
    size_t n = lowpan_frame(datagram[0 .. 400], start, shorter[], src[], dst[], contexts, cast(ushort)(tag - 1));
    assert(!deliver(link, 0) && !deliver(link, 1) && !receiver.receive(shorter[0 .. n], src[], dst[], contexts) && held());
    while (start < 400)
    {
        n = lowpan_frame(datagram[0 .. 400], start, shorter[], src[], dst[], contexts, cast(ushort)(tag - 1));
        Packet* p = receiver.receive(shorter[0 .. n], src[], dst[], contexts);
        assert((p !is null) == (start == 400) && (!p || cast(const(ubyte)[])p.data == datagram[0 .. 400]));
        packet_free(p);
    }
    // and so does one that runs past the end, or ends between eights
    foreach (extra; 0 .. 2)
    {
        foreach (i; 0 .. link.count - 1)
            assert(!deliver(link, i) && held());
        Link other = link;
        other.lengths[link.count - 1] += extra ? 8 : -1;
        assert(!deliver(other, link.count - 1) && !held());
    }

    // one never finished is freed after a minute, with nothing more heard
    assert(!receiver.expire(getTime()));
    assert(!deliver(link, 0) && !deliver(link, 1));
    MonoTime due = receiver.expire(getTime());
    assert(due > getTime() && due <= getTime() + 60.seconds && held());
    assert(receiver.expire(due - 1.msecs) == due && held());
    assert(!receiver.expire(due) && !held());

    // the same tag from another sender, to another destination, by another kind of address or of another size is another datagram's
    static immutable ubyte[2] elsewhere = [0x04, 0x02];
    static immutable ubyte[8] wide = [0x04, 0x01, 0, 0, 0, 0, 0, 0];
    Link sized;
    --tag;
    send(sized, 392);
    assert(!deliver(link, 0));
    const(ubyte)[] second = link.frames[1][0 .. link.lengths[1]];
    assert(!receiver.receive(second, elsewhere[], dst[], contexts) && !receiver.receive(second, src[], elsewhere[], contexts));
    assert(!receiver.receive(second, wide[], dst[], contexts) && !receiver.receive(second, src[], wide[], contexts));
    assert(!deliver(sized, 2) && !deliver(sized, 0));
    foreach (i; 1 .. link.count)
    {
        foreach (which; 0 .. 2)
        {
            Link* l = which ? &sized : &link;
            Packet* p = deliver(*l, i);
            assert((p !is null) == (i == l.count - 1));
            assert(!p || cast(const(ubyte)[])p.data[8 .. $] == datagram[8 .. p.length]);
            packet_free(p);
        }
    }

    // two datagrams arrive interleaved, and a third takes the place of the older
    Link[3] links;
    foreach (ref l; links)
        send(l, 200);
    foreach (ref l; links)
        assert(!deliver(l, 0));
    assert(!deliver(links[0], 1));
    foreach (ref l; links[1 .. $])
    {
        assert(!deliver(l, 1));
        foreach (i; 2 .. l.count)
        {
            Packet* p = deliver(l, i);
            assert((p !is null) == (i == l.count - 1));
            packet_free(p);
        }
    }
    receiver.reset();

    // Selective links can open both slots on a continuation. A third
    // tag must evict just one, and a duplicate must not fill the hole.
    {
        enum stride = 232;
        ubyte[244] part;
        datagram[4 .. 6] = nativeToBigEndian(cast(ushort)(400 - ip_header));
        ubyte mask;
        foreach (id; 1 .. 4)
        {
            size_t pos = stride;
            size_t bytes = lowpan_frame(datagram[0 .. 400], pos, part[], src[], dst[], contexts, cast(ushort)id, stride);
            assert(bytes && pos == 400);
            foreach (duplicate; 0 .. 2)
            {
                assert(!receiver.receive(part[0 .. bytes], src[], dst[], contexts, stride, &mask));
                assert(mask == 1);
            }
        }
        assert(receiver._slots[0].packet && receiver._slots[1].packet);
        foreach (ref slot; receiver._slots)
            assert(slot.key.tag != 1);
        foreach (id; 2 .. 4)
        {
            size_t pos;
            size_t bytes = lowpan_frame(datagram[0 .. 400], pos, part[], src[], dst[], contexts, cast(ushort)id, stride);
            assert(bytes && pos == stride);
            auto complete = receiver.receive(part[0 .. bytes], src[], dst[], contexts, stride, &mask);
            assert(complete && !mask && cast(const(ubyte)[])complete.data == datagram[0 .. 400]);
            packet_free(complete);
        }
        assert(!held());
    }

    // a frame too small to carry anything is refused and moves nothing, and one that can is filled no further than its end
    static immutable ushort[3] starts = [0, 40, 392];
    foreach (at; starts)
    {
        foreach (space; 0 .. 48)
        {
            ubyte[49] frame = 0xA5;
            size_t offset = at;
            size_t length = lowpan_frame(datagram[0 .. 397], offset, frame[0 .. space], src[], dst[], contexts, tag);
            // the header compresses to 36 bytes, and the last 5 bytes need no eight
            size_t least = at == 0 ? fragment_first + 36 : at == 40 ? fragment_next + 8 : fragment_next + 5;
            assert((length != 0) == (space >= least) && length <= space && (offset > at) == (length != 0));
            foreach (b; frame[length .. $])
                assert(b == 0xA5);
        }
    }
    size_t offset;
    assert(!lowpan_frame(datagram[0 .. ip_header - 1], offset, links[0].frames[0][], src[], dst[], contexts, tag) && offset == 0);

    // the smallest frame there is: a header with everything left out but what follows it, which is nothing
    static immutable ubyte[40] bare = [0x60, 0, 0, 0, 0, 0, 59, 64, 0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFE, 0, 0x04, 0x01,
                                       0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFE, 0, 0x04, 0x00];
    ubyte[3] tiny;
    assert(lowpan_frame(bare[], offset, tiny[], src[], dst[], contexts, tag) == 3 && offset == 40);
    Packet* p = receiver.receive(tiny[], src[], dst[], contexts);
    assert(p && cast(const(ubyte)[])p.data == bare[]);
    packet_free(p);
    foreach (cut; 0 .. 3)
        assert(!receiver.receive(tiny[0 .. cut], src[], dst[], contexts));
    foreach (cut; 0 .. 6)
        assert(!receiver.receive(link.frames[1][0 .. cut], src[], dst[], contexts) && !receiver.receive(link.frames[0][0 .. cut], src[], dst[], contexts));
}
