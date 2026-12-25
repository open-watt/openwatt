module protocol.dns.message;

version (dns_message):

import urt.endian : bigEndianToNative, nativeToBigEndian;
import urt.inet : IPv6Addr;
import urt.string;
import urt.traits : is_trivial;

nothrow @nogc:

enum DNSFlags : ushort
{
    QR = 0x8000,        // Response flag
    OPCODE = 0x7800,    // Kind of query
    AA = 0x0400,        // Authoritative answer
    TC = 0x0200,        // Truncated
    RD = 0x0100,        // Recursion desired
    RA = 0x0080,        // Recursion available
    AD = 0x0020,        // Authentic data
    CD = 0x0010,        // Checking disabled
    RCODE = 0x000F      // Response code
}

enum DNSRCode : ubyte
{
    no_error,
    format_error,
    server_failure,
    name_error,
    not_implemented,
    refused
}

enum DNSType : ushort
{
    A = 1,          // IPv4 address
    NS = 2,         // Authoritative name server
    MD = 3,         // Mail destination
    MF = 4,         // Mail forwarder
    CNAME = 5,      // Canonical name
    SOA = 6,        // Start of authority
    MB = 7,         // Mailbox domain name
    MG = 8,         // Mail group member
    MR = 9,         // Mail rename domain name
    NULL = 10,      // Null record
    WKS = 11,       // Well-known services
    PTR = 12,       // Pointer record
    HINFO = 13,     // Host information
    MINFO = 14,     // Mailbox information
    MX = 15,        // Mail exchange
    TXT = 16,       // Text record
    RP = 17,        // Responsible person
    AFSDB = 18,     // AFS database
    X25 = 19,       // X.25 address
    ISDN = 20,      // ISDN address
    RT = 21,        // Route through
    NSAP = 22,      // NSAP address
    NSAP_PTR = 23,  // NSAP pointer
    SIG = 24,       // Signature
    KEY = 25,       // Key
    PX = 26,        // X.400 mail mapping
    GPOS = 27,      // Geographical position
    AAAA = 28,      // IPv6 address
    LOC = 29,       // Location
    NXT = 30,       // Next valid name
    EID = 31,       // Endpoint identifier
    NIMLOC = 32,    // Nimrod locator
    SRV = 33,       // Service locator
    ATMA = 34,      // ATM address
    NAPTR = 35,     // Naming authority pointer
    KX = 36,        // Key exchange
    CERT = 37,      // Certificate
    A6 = 38,        // IPv6 address (obsolete, use AAAA)
    DNAME = 39,     // Non-terminal name redirection
    SINK = 40,      // Sink
    OPT = 41,       // EDNS0 option
    APL = 42,       // Address prefix list
    DS = 43,        // Delegation signer
    SSHFP = 44,     // SSH fingerprint
    IPSECKEY = 45,  // IPSEC key
    RRSIG = 46,     // Resource record signature
    NSEC = 47,      // Next secure
    DNSKEY = 48,    // DNS key
    DHCID = 49,     // DHCP identifier
    NSEC3 = 50,     // Next secure version 3
    NSEC3PARAM = 51,   // NSEC3 parameters
    TLSA = 52,      // TLSA certificate association
    SMIMEA = 53,    // S/MIME cert association
    HIP = 55,       // Host identity protocol
    NINFO = 56,     // NINFO
    RK = 57,        // Resource key
    TALINK = 58,    // Trust anchor link
    CDS = 59,       // Child DS
    CDNSKEY = 60,   // DNSKEY(s) the child wants reflected in DS
    OPENPGPKEY = 61,    // OpenPGP key
    CSYNC = 62,     // Child-to-parent synchronization
    ZONEMD = 63,    // Message digest for DNS zone
    SVCB = 64,      // Service binding
    HTTPS = 65,     // HTTPS binding
    SPF = 99,       // Sender policy framework
    NID = 104,      // Node identifier
    L32 = 105,      // 32-bit locator
    L64 = 106,      // 64-bit locator
    LP = 107,       // Locator pointer
    EUI48 = 108,    // EUI-48 address
    EUI64 = 109,    // EUI-64 address
    ANY = 255,      // Any type
    URI = 256,      // URI
}

enum DNSClass : ushort
{
    IN = 1,     // Internet
    CS = 2,     // CSNET
    CH = 3,     // CHAOS
    HS = 4,     // Hesiod
    ANY = 255   // Any class
}

enum NBNSType : ubyte
{
    workstation = 0x00,
    master_browser = 0x1b,
    domain_controller = 0x1c,
    server = 0x20,
    unknown = 0xFF
}

enum DNSSection : ubyte
{
    question,
    answer,
    authority,
    additional
}

enum size_t max_name = 255;
enum size_t max_rdata = 6 + max_name;

struct DNSQuestion
{
    uint name;
    DNSType type;
    DNSClass class_;
    bool unicast;
}

struct DNSRecord
{
    uint name;
    uint data;
    uint ttl;
    ushort length;
    DNSType type;
    DNSClass class_;
    DNSSection section;
    bool flush;
}

static assert(is_trivial!DNSQuestion && is_trivial!DNSRecord);

// `pos` and `length` never pass the end, and running out moves them there, so whatever follows fails too.
struct ByteReader
{
nothrow @nogc:

    const(ubyte)[] buf;
    size_t pos;
    bool fail;

    const(ubyte)[] bytes(size_t n)
    {
        if (buf.length - pos < n)
        {
            overrun();
            return null;
        }
        const(ubyte)[] b = buf.ptr[pos .. pos + n];
        pos += n;
        return b;
    }

    void overrun()
    {
        fail = true;
        pos = buf.length;
    }
}

struct ByteWriter
{
nothrow @nogc:

    ubyte[] buf;
    size_t length;
    bool fail;

    const(ubyte)[] data() const pure
        => buf[0 .. length];

    ubyte[] reserve(size_t n)
    {
        if (buf.length - length < n)
        {
            overrun();
            return null;
        }
        ubyte[] b = buf.ptr[length .. length + n];
        length += n;
        return b;
    }

    void put(ubyte value)
    {
        ubyte[] b = reserve(1);
        if (b.length)
            b[0] = value;
    }

    void bytes(scope const(ubyte)[] data)
    {
        ubyte[] b = reserve(data.length);
        if (b.length)
            b[] = data[];
    }

    void overrun()
    {
        fail = true;
        length = buf.length;
    }
}

struct DNSReader
{
nothrow @nogc:

    ByteReader r;
    ushort id;
    ushort flags;
    ushort[4] count;
    uint records;

    bool open(const(ubyte)[] message)
    {
        r = ByteReader(message);
        records = 0;
        const(ubyte)[] b = r.bytes(12);
        if (!b.length)
            return false;
        id = b[0 .. 2].bigEndianToNative!ushort;
        flags = b[2 .. 4].bigEndianToNative!ushort;
        foreach (i, ref c; count)
            c = b[4 + i * 2 .. 6 + i * 2][0 .. 2].bigEndianToNative!ushort;
        return true;
    }

    const(ubyte)[] message() const pure
        => r.buf;

    bool question(out DNSQuestion q)
    {
        q.name = cast(uint)r.pos;
        skip_name(r);
        const(ubyte)[] b = r.bytes(4);
        if (!b.length)
            return false;
        q.type = cast(DNSType)b[0 .. 2].bigEndianToNative!ushort;
        ushort class_ = b[2 .. 4].bigEndianToNative!ushort;
        q.class_ = cast(DNSClass)(class_ & 0x7FFF);
        q.unicast = (class_ & 0x8000) != 0;
        return true;
    }

    bool skip_questions()
    {
        DNSQuestion q;
        foreach (i; 0 .. count[DNSSection.question])
            if (!question(q))
                return false;
        return true;
    }

    bool more() const pure
        => records < count[DNSSection.answer] + count[DNSSection.authority] + count[DNSSection.additional];

    bool record(out DNSRecord rec)
    {
        uint n = records++;
        rec.section = n < count[DNSSection.answer] ? DNSSection.answer : n < count[DNSSection.answer] + count[DNSSection.authority] ? DNSSection.authority : DNSSection.additional;
        rec.name = cast(uint)r.pos;
        skip_name(r);
        const(ubyte)[] b = r.bytes(10);
        if (!b.length)
            return false;
        rec.type = cast(DNSType)b[0 .. 2].bigEndianToNative!ushort;
        ushort class_ = b[2 .. 4].bigEndianToNative!ushort;
        rec.class_ = cast(DNSClass)(class_ & 0x7FFF);
        rec.flush = (class_ & 0x8000) != 0;
        rec.ttl = b[4 .. 8].bigEndianToNative!uint;
        rec.length = b[8 .. 10].bigEndianToNative!ushort;
        rec.data = cast(uint)r.pos;
        r.bytes(rec.length);
        return !r.fail && (rec.type != DNSType.AAAA || rec.length == 16);
    }

    ptrdiff_t validate()
    {
        bool edns;
        if (!skip_questions())
            return -1;
        while (more())
        {
            DNSRecord rec;
            size_t at = r.pos;
            if (!record(rec))
            {
                if (!r.fail)
                    return -1;
                r = ByteReader(r.buf, at);
                return skip_name(r) ? 0 : -1;
            }
            if (rec.type == DNSType.OPT)
            {
                if (edns || rec.section != DNSSection.additional || r.buf[rec.name] != 0)
                    return -1;
                edns = true;
            }
            ubyte[max_rdata] data = void;
            if (record_data(r.buf, rec, data).ptr is null)
                return -1;
        }
        return r.pos;
    }
}

struct DNSWriter
{
nothrow @nogc:

    ByteWriter w;
    alias w this;

    ushort[4] count;
    ubyte labels;
    ushort[63] offsets;

    struct Mark
    {
        size_t length;
        ubyte labels;
    }

    this(ubyte[] buffer, ushort id, ushort flags)
    {
        w = ByteWriter(buffer);
        ubyte[] b = w.reserve(12);
        if (!b.length)
            return;
        b[0 .. 2] = nativeToBigEndian(id);
        b[2 .. 4] = nativeToBigEndian(flags);
        b[4 .. 12] = 0;
    }

    // Continues a message that another writer made.
    this(ubyte[] buffer, const(ubyte)[] message)
    {
        w = ByteWriter(buffer);
        w.bytes(message);
        foreach (i, ref c; count)
            c = message[4 + i * 2 .. 6 + i * 2][0 .. 2].bigEndianToNative!ushort;
    }

    Mark mark() const pure
        => Mark(w.length, labels);

    void rollback(ref const Mark m)
    {
        w.length = m.length;
        w.fail = false;
        labels = m.labels;
    }

    void question(const(ubyte)[] name, DNSType type, ushort class_)
    {
        put_name(name);
        ubyte[] b = w.reserve(4);
        if (!b.length)
            return;
        b[0 .. 2] = nativeToBigEndian(ushort(type));
        b[2 .. 4] = nativeToBigEndian(class_);
        ++count[DNSSection.question];
    }

    size_t record(const(ubyte)[] name, DNSType type, ushort class_, uint ttl)
    {
        put_name(name);
        ubyte[] b = w.reserve(10);
        if (b.length)
        {
            b[0 .. 2] = nativeToBigEndian(ushort(type));
            b[2 .. 4] = nativeToBigEndian(class_);
            b[4 .. 8] = nativeToBigEndian(ttl);
        }
        return w.length;
    }

    void end_record(DNSSection section, size_t data)
    {
        if (w.fail || w.length - data > ushort.max)
            return w.overrun();
        w.buf.ptr[data - 2 .. data][0 .. 2] = nativeToBigEndian(cast(ushort)(w.length - data));
        ++count[section];
    }

    void put_name(const(ubyte)[] wire, bool compress = true)
    {
        for (size_t i = 0; i < wire.length && wire[i] != 0; i += 1 + wire[i])
        {
            if (w.fail)
                return;
            if (compress)
            {
                foreach (at; offsets[0 .. labels])
                {
                    if (name_equal(w.data, at, wire[i .. $]))
                    {
                        ubyte[] b = w.reserve(2);
                        if (b.length)
                            b[0 .. 2] = nativeToBigEndian(cast(ushort)(0xC000 | at));
                        return;
                    }
                }
            }
            if (w.length < 0x4000 && labels < offsets.length)
                offsets[labels++] = cast(ushort)w.length;
            w.bytes(wire[i .. i + 1 + wire[i]]);
        }
        w.put(0);
    }

    const(ubyte)[] message()
    {
        if (w.fail || w.length < 12)
            return null;
        foreach (i, c; count)
            w.buf.ptr[4 + i * 2 .. 6 + i * 2][0 .. 2] = nativeToBigEndian(c);
        return w.data;
    }
}

size_t read_name(ref ByteReader r, ubyte[] wire)
{
    const(ubyte)[] msg = r.buf;
    size_t at = r.pos;
    size_t end = 0;
    size_t length = 0;
    size_t limit = wire.length < max_name ? wire.length : max_name;
    while (true)
    {
        if (at >= msg.length)
            break;
        ubyte len = msg[at];
        if ((len & 0xC0) == 0xC0)
        {
            if (at + 1 >= msg.length)
                break;
            size_t target = ((len & 0x3F) << 8) | msg[at + 1];
            if (!end)
                end = at + 2;
            // RFC 1035 section 4.1.4: a pointer refers to a prior name, which also bounds the walk.
            if (target >= at)
                break;
            at = target;
            continue;
        }
        if ((len & 0xC0) || len + 1 > msg.length - at || len + 1 > limit - length)
            break;
        wire[length .. length + len + 1] = msg[at .. at + len + 1];
        length += len + 1;
        at += len + 1;
        if (len == 0)
        {
            r.pos = end ? end : at;
            return length;
        }
    }
    r.overrun();
    return 0;
}

bool skip_name(ref ByteReader r)
{
    ubyte[max_name] wire = void;
    return read_name(r, wire[]) != 0;
}

IPv6Addr read_aaaa(const(ubyte)[] data) pure
{
    IPv6Addr a;
    foreach (i, ref word; a.s)
        word = data[i * 2 .. i * 2 + 2][0 .. 2].bigEndianToNative!ushort;
    return a;
}

size_t name_at(const(ubyte)[] msg, size_t at, ubyte[] wire)
{
    ByteReader r = ByteReader(msg, at);
    return read_name(r, wire);
}

bool name_equal(const(ubyte)[] msg, size_t at, const(ubyte)[] wire)
{
    ubyte[max_name] name = void;
    size_t n = name_at(msg, at, name[]);
    return n && wire_equal(name[0 .. n], wire);
}

bool wire_equal(const(ubyte)[] a, const(ubyte)[] b) pure
{
    if (a.length != b.length)
        return false;
    foreach (i; 0 .. a.length)
        if (a[i] != b[i] && ((a[i] | 0x20) != (b[i] | 0x20) || !is_alpha(a[i])))
            return false;
    return true;
}

bool is_dot_local(const(ubyte)[] name)
{
    static immutable ubyte[] local = cast(immutable(ubyte)[])"\x05local\x00";
    return name.length > local.length && name[$ - local.length] == 5 && wire_equal(name[$ - local.length .. $], local);
}

// Both take a message whose only question is not compressed.
size_t question_end(const(ubyte)[] msg)
{
    size_t at = 12;
    while (msg[at] != 0)
        at += 1 + msg[at];
    return at + 5;
}

bool same_question(const(ubyte)[] msg, const(ubyte)[] question)
{
    size_t name = question.length - 4;
    return msg.length >= 12 + question.length && wire_equal(msg[12 .. 12 + name], question[0 .. name]) && msg[12 + name .. 12 + question.length] == question[name .. $];
}

const(ubyte)[] record_data(const(ubyte)[] msg, ref const DNSRecord rec, ref ubyte[max_rdata] buf)
{
    size_t fixed;
    switch (rec.type)
    {
        case DNSType.PTR, DNSType.CNAME, DNSType.NS, DNSType.DNAME:
            break;
        case DNSType.SRV:
            if (rec.length < 7)
                return null;
            fixed = 6;
            break;
        default:
            return msg[rec.data .. rec.data + rec.length];
    }
    buf[0 .. fixed] = msg[rec.data .. rec.data + fixed];
    ByteReader r = ByteReader(msg, rec.data + fixed);
    size_t n = read_name(r, buf[fixed .. $]);
    if (!n || r.pos != rec.data + rec.length)
        return null;
    return buf[0 .. fixed + n];
}

// Copies a record's data into another message, where its compressed names would point at the wrong place.
void copy_data(ref DNSWriter w, const(ubyte)[] msg, ref const DNSRecord rec)
{
    size_t fixed, names;
    switch (rec.type)
    {
        case DNSType.NS, DNSType.MD, DNSType.MF, DNSType.CNAME, DNSType.MB, DNSType.MG, DNSType.MR, DNSType.PTR, DNSType.NXT, DNSType.DNAME:
            names = 1;
            break;
        case DNSType.SOA, DNSType.MINFO, DNSType.RP:
            names = 2;
            break;
        case DNSType.MX, DNSType.AFSDB, DNSType.RT:
            fixed = 2;
            names = 1;
            break;
        case DNSType.PX:
            fixed = 2;
            names = 2;
            break;
        case DNSType.SRV:
            fixed = 6;
            names = 1;
            break;
        case DNSType.SIG:
            fixed = 18;
            names = 1;
            break;
        case DNSType.NAPTR:
            fixed = 4;
            foreach (_; 0 .. 3)
                if (fixed < rec.length)
                    fixed += 1 + msg[rec.data + fixed];
            names = 1;
            break;
        default:
            break;
    }
    ByteReader r = ByteReader(msg[0 .. rec.data + rec.length], rec.data);
    w.bytes(r.bytes(fixed));
    foreach (_; 0 .. names)
    {
        ubyte[max_name] name = void;
        w.put_name(name[0 .. read_name(r, name[])], rec.type <= DNSType.MX);
    }
    w.bytes(r.bytes(r.buf.length - r.pos));
    if (r.fail)
        w.overrun();
}

// The restricted form of RFC 6762 section 6.1, which covers types below 256.
bool nsec_denies(const(ubyte)[] msg, ref const DNSRecord rec, DNSType type)
{
    ByteReader r = ByteReader(msg[0 .. rec.data + rec.length], rec.data);
    if (type > 255 || !skip_name(r) || r.buf.length - r.pos < 3 || r.buf[r.pos] != 0 || r.buf[r.pos + 1] != r.buf.length - r.pos - 2)
        return false;
    const(ubyte)[] map = r.buf[r.pos + 2 .. $];
    return map.length && map.length <= 32 && (type / 8 >= map.length || !(map[type / 8] & (0x80 >> type % 8)));
}

bool put_label(ref ByteWriter w, const(char)[] label)
{
    if (!label.length || label.length > 63)
        return false;
    w.put(cast(ubyte)label.length);
    w.bytes(cast(const(ubyte)[])label);
    return !w.fail;
}

bool put_labels(ref ByteWriter w, const(char)[] name)
{
    size_t start = 0;
    foreach (i; 0 .. name.length + 1)
    {
        if (i < name.length && name[i] != '.')
            continue;
        if (!put_label(w, name[start .. i]))
            return false;
        start = i + 1;
    }
    return true;
}

void name_text(const(ubyte)[] wire, ref MutableString!0 text)
{
    for (size_t i = 0; i < wire.length && wire[i] != 0; i += 1 + wire[i])
    {
        if (text.length)
            text ~= '.';
        foreach (c; cast(const(char)[])wire[i + 1 .. i + 1 + wire[i]])
        {
            if (c == '.' || c == '\\')
                text ~= '\\';
            text ~= c;
        }
    }
}


private:

bool is_alpha(ubyte c) pure
    => (c | 0x20) >= 'a' && (c | 0x20) <= 'z';


static assert(is_trivial!ByteReader && is_trivial!ByteWriter);
static assert(is_trivial!DNSReader && is_trivial!DNSWriter && is_trivial!(DNSWriter.Mark));

unittest
{
    ubyte[4] room;
    ByteWriter w = ByteWriter(room[]);
    w.put(1);
    w.reserve(2)[0 .. 2] = nativeToBigEndian(ushort(0x0203));
    assert(!w.reserve(2).length && w.fail);
    w.put(0xFF);
    assert(w.fail && room == [ 1, 2, 3, 0 ], "a smaller write cannot follow a failed one");

    ByteReader r = ByteReader(room[]);
    assert(r.bytes(3) == [ 1, 2, 3 ] && r.bytes(0).ptr && !r.fail);
    assert(!r.bytes(2).length && r.fail);
    assert(!r.bytes(1).length, "a smaller read cannot follow a failed one");
}

unittest
{
    static immutable ubyte[] host = cast(immutable(ubyte)[])"\x06host-1\x05local\x00";
    static immutable ubyte[] host_upper = cast(immutable(ubyte)[])"\x06HOST-1\x05LOCAL\x00";
    static immutable ubyte[] type = cast(immutable(ubyte)[])"\x08_matterc\x04_udp\x05local\x00";
    static immutable ubyte[] instance = cast(immutable(ubyte)[])"\x09ABCD.1234\x08_matterc\x04_udp\x05local\x00";

    ubyte[512] buffer;
    DNSWriter w = DNSWriter(buffer[], 0x1234, DNSFlags.AA | DNSFlags.QR);
    w.question(type, DNSType.PTR, DNSClass.IN | 0x8000);
    size_t at = w.record(type, DNSType.PTR, DNSClass.IN, 120);
    w.put_name(instance);
    w.end_record(DNSSection.answer, at);
    at = w.record(instance, DNSType.SRV, DNSClass.IN, 120);
    w.bytes(cast(const(ubyte)[])"\x00\x00\x00\x00\x15\xA4");
    w.put_name(host);
    w.end_record(DNSSection.authority, at);
    at = w.record(host_upper, DNSType.AAAA, DNSClass.IN | 0x8000, 120);
    static immutable ubyte[16] address = [ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 ];
    w.bytes(address[]);
    w.end_record(DNSSection.additional, at);
    const(ubyte)[] m = w.message();
    assert(m.length == 116);

    DNSReader rd;
    assert(rd.open(m) && rd.id == 0x1234 && rd.flags == (DNSFlags.AA | DNSFlags.QR));
    assert(rd.validate() == m.length);
    assert(rd.open(m));
    DNSQuestion q;
    assert(rd.question(q) && q.type == DNSType.PTR && q.unicast && name_equal(m, q.name, type));
    DNSRecord rec;
    ubyte[max_rdata] data;
    assert(rd.record(rec) && rec.section == DNSSection.answer && rec.ttl == 120 && record_data(m, rec, data) == instance);
    assert(rd.record(rec) && rec.section == DNSSection.authority && name_equal(m, rec.name, instance));
    const(ubyte)[] srv = record_data(m, rec, data);
    assert(srv.length == 6 + host.length && srv[4 .. 6] == [ 0x15, 0xa4 ] && srv[6 .. $] == host);
    assert(rd.record(rec) && rec.section == DNSSection.additional && rec.flush && record_data(m, rec, data) == address[]);
    assert(name_equal(m, rec.name, host) && !rd.more());

    assert(rd.open(m[0 .. $ - 4]) && rd.validate() == 0);
    foreach (end; at - 10 .. at)
        assert(rd.open(m[0 .. end]) && rd.validate() == 0, "cut inside the fixed header");
    ubyte pointer = buffer[at - 11];
    buffer[at - 11] = cast(ubyte)(at - 12);
    foreach (end; at - 10 .. at)
        assert(rd.open(m[0 .. end]) && rd.validate() == -1, "the owner points at itself");
    buffer[at - 11] = pointer;
    buffer[at - 2 .. at] = nativeToBigEndian(ushort(15));
    assert(rd.open(m[0 .. $ - 1]) && rd.validate() == -1, "AAAA must contain a complete IPv6 address");
    buffer[at - 2 .. at] = nativeToBigEndian(ushort(17));
    assert(rd.open(buffer[0 .. m.length + 1]) && rd.validate() == -1);
    w = DNSWriter(buffer[], 0, 0);
    at = w.record(host, cast(DNSType)65280, DNSClass.IN, 120);
    w.bytes(address[0 .. 15]);
    w.end_record(DNSSection.answer, at);
    m = w.message();
    assert(rd.open(m) && rd.validate() == m.length && rd.open(m));
    assert(rd.record(rec) && record_data(m, rec, data) == address[0 .. 15]);

    DNSWriter tiny = DNSWriter(buffer[0 .. 35], 0, 0);
    DNSWriter.Mark mark = tiny.mark();
    at = tiny.record(instance, DNSType.TXT, DNSClass.IN, 1);
    tiny.bytes(address[]);
    tiny.end_record(DNSSection.answer, at);
    assert(tiny.fail && !tiny.message().length);
    tiny.rollback(mark);
    assert(tiny.message().length == 12);
    at = tiny.record(instance[$ - 7 .. $], cast(DNSType)65280, DNSClass.IN, 120);
    tiny.bytes(address[0 .. 4]);
    tiny.end_record(DNSSection.answer, at);
    m = tiny.message();
    assert(rd.open(m) && rd.validate() == m.length && rd.open(m) && rd.record(rec));
    assert(name_at(m, rec.name, data[]) == 7 && data[0 .. 7] == instance[$ - 7 .. $] && record_data(m, rec, data) == address[0 .. 4]);

    static immutable ubyte[] target = cast(immutable(ubyte)[])"\x03new\x04zone\x04test\x00";
    static immutable ubyte[] owner = cast(immutable(ubyte)[])"\x03old\x04zone\x04test\x00";
    w = DNSWriter(buffer[], 0, 0);
    at = w.record(owner, DNSType.DNAME, DNSClass.IN, 120);
    w.put_name(target, false);
    w.end_record(DNSSection.answer, at);
    at = w.record(target, DNSType.CNAME, DNSClass.IN, 120);
    w.put_name(target);
    w.end_record(DNSSection.answer, at);
    m = w.message();
    assert(m.length == 12 + 15 + 10 + 15 + 2 + 10 + 2);
    assert(m[37 .. 52] == target);
    assert(rd.open(m) && rd.validate() == m.length && rd.open(m));
    while (rd.more())
        assert(rd.record(rec) && record_data(m, rec, data) == target);

    w = DNSWriter(buffer[], 0, 0);
    foreach (i; 0 .. 40)
    {
        ubyte[max_name] nested;
        ByteWriter n = ByteWriter(nested[]);
        foreach_reverse (j; 0 .. i + 1)
        {
            char[1] label = cast(char)('a' + j % 26);
            put_label(n, label[]);
        }
        put_labels(n, "local");
        n.put(0);
        w.question(n.data, DNSType.AAAA, DNSClass.IN);
    }
    m = w.message();
    assert(m.length && rd.open(m) && rd.validate() == m.length && rd.count[DNSSection.question] == 40);

    static immutable ubyte[17] looped = [ 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0xC0, 12, 0, 1, 0 ];
    static immutable ubyte[21] forward = [ 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0xC0, 14, 1, 'a', 0, 0, 1, 0, 1 ];
    static immutable ubyte[18] beyond = [ 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0xC0, 40, 0, 1, 0, 1 ];
    static immutable ubyte[19] cycle = [ 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 'a', 0xC0, 12, 0, 1, 0 ];
    foreach (bad; [ looped[], forward[], beyond[], cycle[] ])
        assert(rd.open(bad) && rd.validate() == -1);

    assert(wire_equal(host, host_upper) && !wire_equal(host, type));
    static immutable ubyte[] at_sign = cast(immutable(ubyte)[])"\x01@\x00";
    static immutable ubyte[] backtick = cast(immutable(ubyte)[])"\x01`\x00";
    assert(!wire_equal(at_sign, backtick));

    ubyte[64] room;
    ByteWriter b = ByteWriter(room[]);
    assert(!put_labels(b, "a..b"));
    b = ByteWriter(room[]);
    assert(put_label(b, "AB.CD") && put_labels(b, "_x._udp") && b.data == cast(const(ubyte)[])"\x05AB.CD\x02_x\x04_udp");
    MutableString!0 text;
    name_text(instance, text);
    assert(text[] == "ABCD\\.1234._matterc._udp.local");
}
