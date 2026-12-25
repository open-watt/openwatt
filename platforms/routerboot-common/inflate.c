// Raw deflate decoder for the netboot stub.
#include <stdint.h>

struct stream
{
    const uint8_t *in, *in_end;
    uint32_t hold;
    unsigned held;
    int failed;
};

struct table
{
    uint16_t entry[1 << 15]; // symbol << 4 | code length
    unsigned bits;
};

static uint32_t peek(struct stream *s, unsigned count)
{
    while (s->held < count)
    {
        // The last code can be shorter than the lookup, so reading past the end only fails if the bits are used.
        s->hold |= (uint32_t)(s->in < s->in_end ? *s->in : 0) << s->held;
        ++s->in;
        s->held += 8;
    }
    return s->hold & ((1u << count) - 1);
}

static void drop(struct stream *s, unsigned count)
{
    s->hold >>= count;
    s->held -= count;
    if (s->in - s->held / 8 > s->in_end)
        s->failed = 1;
}

static uint32_t take(struct stream *s, unsigned count)
{
    uint32_t value = peek(s, count);
    drop(s, count);
    return value;
}

static void build(struct table *t, const uint8_t *lengths, unsigned count)
{
    unsigned code = 0;
    t->bits = 1;
    for (unsigned i = 0; i < count; ++i)
        if (lengths[i] > t->bits)
            t->bits = lengths[i];
    for (unsigned i = 0; i < 1u << t->bits; ++i)
        t->entry[i] = 0;
    for (unsigned length = 1; length <= t->bits; ++length, code <<= 1)
        for (unsigned symbol = 0; symbol < count; ++symbol)
        {
            if (lengths[symbol] != length)
                continue;
            unsigned reversed = 0;
            for (unsigned i = 0; i < length; ++i)
                reversed |= (code >> i & 1) << (length - 1 - i);
            for (unsigned i = reversed; i < 1u << t->bits; i += 1u << length)
                t->entry[i] = (uint16_t)(symbol << 4 | length);
            ++code;
        }
}

static unsigned decode(struct stream *s, const struct table *t)
{
    unsigned entry = t->entry[peek(s, t->bits)];
    if (!entry)
        s->failed = 1;
    drop(s, entry & 15);
    return entry >> 4;
}

static void read_tables(struct stream *s, struct table *literals, struct table *distances)
{
    static const uint8_t order[19] = { 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
    uint8_t lengths[320 + 138];
    unsigned literal_count = take(s, 5) + 257, distance_count = take(s, 5) + 1, code_count = take(s, 4) + 4;
    for (unsigned i = 0; i < 19; ++i)
        lengths[order[i]] = i < code_count ? (uint8_t)take(s, 3) : 0;
    build(literals, lengths, 19);
    for (unsigned i = 0; i < literal_count + distance_count && !s->failed;)
    {
        unsigned symbol = decode(s, literals), repeat = 1, value = symbol;
        if (symbol == 16)
        {
            value = i ? lengths[i - 1] : 0;
            repeat = 3 + take(s, 2);
        }
        else if (symbol > 16)
        {
            value = 0;
            repeat = symbol == 17 ? 3 + take(s, 3) : 11 + take(s, 7);
        }
        while (repeat--)
            lengths[i++] = (uint8_t)value;
    }
    if (s->failed)
        return;
    build(literals, lengths, literal_count);
    build(distances, lengths + literal_count, distance_count);
}

static void fixed_tables(struct table *literals, struct table *distances)
{
    uint8_t lengths[288];
    for (unsigned i = 0; i < 288; ++i)
        lengths[i] = i < 144 ? 8 : i < 256 ? 9 : i < 280 ? 7 : 8;
    build(literals, lengths, 288);
    for (unsigned i = 0; i < 30; ++i)
        lengths[i] = 5;
    build(distances, lengths, 30);
}

// Returns the end of the output, or null if the data is damaged or does not fit. `work` holds the two tables.
uint8_t *inflate(uint8_t *out, uint8_t *out_end, const uint8_t *in, const uint8_t *in_end, struct table *work)
{
    struct stream s = { in, in_end, 0, 0, 0 };
    uint8_t *const start = out;
    unsigned last;
    do
    {
        last = take(&s, 1);
        unsigned type = take(&s, 2);
        if (type == 0)
        {
            drop(&s, s.held & 7);
            unsigned length = take(&s, 16);
            if ((take(&s, 16) ^ length) != 0xffff || length > (uint32_t)(out_end - out))
                return 0;
            while (length-- && !s.failed)
                *out++ = (uint8_t)take(&s, 8);
            continue;
        }
        if (type == 1)
            fixed_tables(&work[0], &work[1]);
        else if (type == 2)
            read_tables(&s, &work[0], &work[1]);
        else
            return 0;
        while (!s.failed)
        {
            unsigned symbol = decode(&s, &work[0]);
            if (symbol == 256)
                break;
            if (symbol < 256)
            {
                if (out == out_end)
                    return 0;
                *out++ = (uint8_t)symbol;
                continue;
            }
            symbol -= 257;
            unsigned extra = symbol < 8 || symbol == 28 ? 0 : (symbol - 4) / 4;
            unsigned length = symbol < 8 ? symbol + 3 : symbol == 28 ? 258 : ((4 + (symbol & 3)) << extra) + 3;
            length += take(&s, extra);
            symbol = decode(&s, &work[1]);
            extra = symbol < 4 ? 0 : (symbol - 2) / 2;
            if (extra > 13)
                return 0;
            uint32_t distance = (symbol < 4 ? symbol : (2 + (symbol & 1)) << extra) + 1;
            distance += take(&s, extra);
            if (distance > (uint32_t)(out - start) || length > (uint32_t)(out_end - out))
                return 0;
            for (const uint8_t *from = out - distance; length--;)
                *out++ = *from++;
        }
    }
    while (!last && !s.failed);
    return s.failed ? 0 : out;
}
