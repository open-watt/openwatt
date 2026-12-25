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
size_t lowpan_frame(const(ubyte)[] datagram, ref size_t offset, ubyte[] frame, const(ubyte)[] src, const(ubyte)[] dst, ref const LowpanContexts contexts, ushort tag)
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
    Packet* receive(const(ubyte)[] payload, const(ubyte)[] src, const(ubyte)[] dst, ref const LowpanContexts contexts)
    {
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
                return payload.length > fragment_next ? next_fragment(payload[fragment_next .. $], payload[4] << 3, key) : null;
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

        Slot* slot;
        if (end < size)
        {
            slot = &_slots[0];
            foreach (ref s; _slots)
            {
                if (s.packet && s.key == key)
                {
                    if (s.has(0, end))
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
        }

    private:
        bool ended(size_t at) const
            => (ends[at >> 8] >> (at >> 3 & 31) & 1) != 0;
    }

    Slot[2] _slots;

    // only a datagram's last fragment may end between eights
    static bool is_boundary(size_t end, size_t size)
        => end == size || (end < size && !(end & 7));

    // A link retries in order, so a gap is a loss, and an overlap is another datagram's.
    Packet* next_fragment(const(ubyte)[] payload, size_t offset, ref const Key key)
    {
        foreach (ref s; _slots)
        {
            if (!s.packet || s.key != key)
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
enum size_t udp_header = 8;
enum size_t hop_options = 8;        // the only size taken
enum size_t max_expanded = ip_header + hop_options + udp_header;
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

    bool udp = datagram[6] == 17 && datagram.length >= ip_header + udp_header;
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
        consumed = ip_header + udp_header;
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
    ubyte[max_compressed + 2 + hop_options] fields = 0;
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

    bool more = (first & 4) != 0;
    if (!more)
        header[6] = *p++;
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
    ubyte* next_header = &header[6];
    // the hop-by-hop options of multicast that crosses a mesh (RFC 6282 4.2)
    // TODO: a whole IPv6 datagram inside this one, which is how multicast from beyond the mesh crosses it
    if (more && (*p & 0xFE) == 0xE0)
    {
        *next_header = 0;
        next_header = &header[ip_header];
        more = *p++ & 1;
        if (!more)
            *next_header = *p++;
        size_t options = *p++;
        if (options > hop_options - 2)
            return 0;
        header[ip_header + 2 .. ip_header + 2 + options] = p[0 .. options];
        // the padding that the sender left out
        if (options < hop_options - 3)
        {
            header[ip_header + 2 + options] = 1;
            header[ip_header + 3 + options] = cast(ubyte)(hop_options - 4 - options);
        }
        p += options;
        have += hop_options;
    }
    if (more)
    {
        *next_header = 17;
        uint ports = *p++;
        if ((ports & 0xFC) != 0xF0)
            return 0;
        ubyte[] u = header[have .. $];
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
        have += udp_header;
    }

    used = p - fields.ptr;
    if (used > frame.length)
        return 0;
    if (size == 0)
        size = have + frame.length - used;
    if (size < have)
        return 0;
    header[4 .. 6] = nativeToBigEndian(cast(ushort)(size - ip_header));
    if (more)
        header[have - 4 .. have - 2] = nativeToBigEndian(cast(ushort)(size - have + udp_header));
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

    // multicast for a whole mesh carries its options ahead of UDP, short of their padding
    static immutable ubyte[16] meshed = [0x7E, 0x3B, 0x03, 0xE1, 4, 0x6D, 2, 0x40, 9, 0xF0, 0xF0, 0xBF, 0xF0, 0xBF, 0xAA, 0xBB];
    static immutable ubyte[16] options = [17, 0, 0x6D, 2, 0x40, 9, 1, 0, 0xF0, 0xBF, 0xF0, 0xBF, 0, 11, 0xAA, 0xBB];
    ubyte[max_expanded] whole;
    size_t taken;
    assert(expand(meshed[], short_a[], short_b[], contexts, whole, taken, 59) == 56 && taken == meshed.length);
    assert(whole[4 .. 8] == cast(const(ubyte)[4])[0, 19, 0, 64] && whole[40 .. 56] == options[]);
    foreach (cut; 0 .. meshed.length)
        assert(expand(meshed[0 .. cut], short_a[], short_b[], contexts, whole, taken, 59) == 0);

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
