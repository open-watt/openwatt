// The interaction model: reading, writing and watching attributes, and invoking commands.
module protocol.matter.im;

version (matter):

import protocol.matter.channel : im_revision;
import protocol.matter.tlv;

nothrow @nogc:


enum ushort any_endpoint = ushort.max;
enum uint any_id = uint.max;

struct Path
{
    ushort endpoint = any_endpoint;
    uint cluster = any_id;
    uint id = any_id;       // an attribute or a command

    // What is left out of this path stands for everything.
    bool covers(ref const Path path) const pure nothrow @nogc
        => (endpoint == path.endpoint || endpoint == any_endpoint) && (cluster == path.cluster || cluster == any_id) && (id == path.id || id == any_id);
}

// Called with each value in a report, or with null and the reason there is none.
alias ReportHandler = void delegate(ref const Path path, const(TLVReader)* value, ubyte status) nothrow @nogc;

enum ReportFlags : ubyte
{
    none,
    more = 1,       // answer to get the next part
    no_answer = 2,
    invalid = 4,    // not a report
}

size_t write_read(ubyte[] output, ref const Path path)
{
    TLVWriter w = TLVWriter(output);
    w.structure();
    w.array(0);
    put_attribute_path(w, tlv_anonymous, path);
    w.end();
    w.flag(3, false);       // not only what belongs to our fabric
    return finish(w);
}

size_t write_subscribe(ubyte[] output, ref const Path path, ushort min_seconds, ushort max_seconds)
{
    TLVWriter w = TLVWriter(output);
    w.structure();
    w.flag(0, false);       // this replaces our other subscriptions
    w.unsigned(1, min_seconds);
    w.unsigned(2, max_seconds);
    w.array(3);
    put_attribute_path(w, tlv_anonymous, path);
    w.end();
    w.flag(7, false);
    return finish(w);
}

// `value` is one encoded member with context tag 2.
size_t write_write(ubyte[] output, ref const Path path, const(ubyte)[] value)
{
    TLVWriter w = TLVWriter(output);
    w.structure();
    w.flag(0, false);
    w.flag(1, false);       // not timed
    w.array(2);
    w.structure();
    put_attribute_path(w, 1, path);
    w.raw(value);
    w.end();
    w.end();
    return finish(w);
}

// `fields` is the encoded members of the command.
size_t write_invoke(ubyte[] output, ref const Path path, const(ubyte)[] fields)
{
    TLVWriter w = TLVWriter(output);
    w.structure();
    w.flag(0, false);
    w.flag(1, false);       // not timed
    w.array(2);
    w.structure();
    w.list(0);
    w.unsigned(0, path.endpoint);
    w.unsigned(1, path.cluster);
    w.unsigned(2, path.id);
    w.end();
    w.structure(1);
    w.raw(fields);
    w.end();
    w.end();
    w.end();
    return finish(w);
}

size_t write_status(ubyte[] output, ubyte status)
{
    TLVWriter w = TLVWriter(output);
    w.structure();
    w.unsigned(0, status);
    return finish(w);
}

ubyte read_status(const(ubyte)[] message)
{
    TLVReader r = tlv_message(message);
    return r.next() && r.tag == 0 ? cast(ubyte)r.value : status_failure;
}

enum ubyte status_failure = 1;

// Without a handler this reads only the flags.
ReportFlags read_report(const(ubyte)[] message, scope ReportHandler handler)
{
    ReportFlags flags;
    TLVReader r = tlv_message(message);
    if (r.data is null)
        return ReportFlags.invalid;
    while (r.next())
    {
        if (r.tag == 3 && r.value)
            flags |= ReportFlags.more;
        else if (r.tag == 4 && r.value)
            flags |= ReportFlags.no_answer;
        else if (r.tag == 1 && handler)
        {
            TLVReader reports = TLVReader(r.bytes);
            while (reports.next())
            {
                // each is a structure of either a status (0) or the data (1)
                TLVReader report = TLVReader(reports.bytes);
                if (report.next())
                    read_item(report.bytes, report.tag == 1, handler);
            }
        }
    }
    return flags;
}

// The outcome of a write or an invocation of `request`, which fails when the answer is to something else.
// A command may answer with a command of its own, whose identifier is in `response`, and with fields.
ubyte read_response(const(ubyte)[] message, bool invoke, ref const Path request, out uint response, out const(ubyte)[] fields)
{
    Path path;
    TLVReader r = tlv_message(message);
    while (r.next())
    {
        if (r.tag != (invoke ? 1 : 0) || r.type != TLVType.array)
            continue;
        TLVReader item = TLVReader(r.bytes);
        if (!item.next())
            break;
        const(ubyte)[] body_ = item.bytes;
        bool has_data;
        if (invoke)
        {
            // a structure of either the response command (0) or a status (1)
            TLVReader answer = TLVReader(body_);
            if (!answer.next())
                break;
            body_ = answer.bytes;
            has_data = answer.tag == 0;
        }
        ubyte result = has_data ? 0 : status_failure;
        TLVReader members = TLVReader(body_);
        while (members.next())
        {
            if (members.tag == 0)
                read_path(members.bytes, invoke ? 0 : 2, path);
            else if (members.tag == 1 && has_data)
                fields = members.bytes;
            else if (members.tag == 1)
                result = status_of(members.bytes);
        }
        response = path.id;
        if (path.endpoint != request.endpoint || path.cluster != request.cluster || (!has_data && path.id != request.id))
            return status_failure;
        return result;
    }
    return status_failure;
}


private:

void read_item(const(ubyte)[] item, bool data, scope ReportHandler handler)
{
    Path path;
    TLVReader r = TLVReader(item);
    while (r.next())
    {
        if (r.tag == (data ? 1 : 0))
            read_path(r.bytes, 2, path);
        else if (data && r.tag == 2)
            handler(path, &r, 0);
        else if (!data && r.tag == 1)
            handler(path, null, status_of(r.bytes));
    }
}

ubyte status_of(const(ubyte)[] status)
{
    TLVReader r = TLVReader(status);
    return r.next() && r.tag == 0 ? cast(ubyte)r.value : status_failure;
}

// The endpoint has the tag `first`, and the cluster and the rest follow it.
void read_path(const(ubyte)[] encoded, int first, ref Path path)
{
    TLVReader r = TLVReader(encoded);
    while (r.next())
    {
        if (r.tag == first)
            path.endpoint = cast(ushort)r.value;
        else if (r.tag == first + 1)
            path.cluster = cast(uint)r.value;
        else if (r.tag == first + 2)
            path.id = cast(uint)r.value;
    }
}

void put_attribute_path(ref TLVWriter w, int tag, ref const Path path)
{
    w.list(tag);
    if (path.endpoint != any_endpoint)
        w.unsigned(2, path.endpoint);
    if (path.cluster != any_id)
        w.unsigned(3, path.cluster);
    if (path.id != any_id)
        w.unsigned(4, path.id);
    w.end();
}

size_t finish(ref TLVWriter w)
{
    w.unsigned(0xFF, im_revision);
    w.end();
    return w.failed ? 0 : w.length;
}


unittest
{
    ubyte[128] buffer;
    Path path = Path(1, 6, 0);
    size_t n = write_read(buffer, path);
    static immutable ubyte[21] read = [
        0x15, 0x36, 0x00, 0x17, 0x24, 0x02, 0x01, 0x24, 0x03, 0x06, 0x24, 0x04, 0x00, 0x18, 0x18, 0x28, 0x03, 0x24, 0xFF, 0x0B, 0x18,
    ];
    assert(buffer[0 .. n] == read);
    path = Path();
    n = write_subscribe(buffer, path, 1, 60);
    static immutable ubyte[22] subscribe = [
        0x15, 0x28, 0x00, 0x24, 0x01, 0x01, 0x24, 0x02, 0x3C, 0x36, 0x03, 0x17, 0x18, 0x18, 0x28, 0x07, 0x24, 0xFF, 0x0B, 0x18, 0, 0,
    ];
    assert(buffer[0 .. n] == subscribe[0 .. 20]);
    assert(write_read(buffer[0 .. 20], Path(1, 6, 0)) == 0);

    // a report with a value, a missing attribute, and more to come
    static immutable ubyte[56] report = [
        0x15, 0x36, 0x01,
        0x15, 0x35, 0x01, 0x24, 0x00, 0x05, 0x37, 0x01, 0x24, 0x02, 0x01, 0x24, 0x03, 0x06, 0x24, 0x04, 0x00, 0x18, 0x29, 0x02, 0x18, 0x18,
        0x15, 0x35, 0x00, 0x37, 0x00, 0x24, 0x02, 0x02, 0x24, 0x03, 0x06, 0x18, 0x35, 0x01, 0x24, 0x00, 0x7F, 0x18, 0x18, 0x18,
        0x18, 0x29, 0x03, 0x24, 0xFF, 0x0B, 0x18, 0, 0, 0, 0,
    ];
    static struct Seen
    {
        uint count;
        Path[2] paths;
        ubyte[2] statuses;
        bool on;

        void add(ref const Path path, const(TLVReader)* value, ubyte status) nothrow @nogc
        {
            paths[count] = path;
            statuses[count++] = status;
            if (value)
                on = value.type == TLVType.true_;
        }
    }
    Seen seen;
    assert(read_report(report[0 .. 52], null) == ReportFlags.more);
    assert(read_report(report[0 .. 51], &seen.add) == ReportFlags.invalid && !seen.count, "one cut short is no report");
    assert(read_report(report[0 .. 52], &seen.add) == ReportFlags.more);
    assert(seen.count == 2 && seen.on && seen.paths[0] == Path(1, 6, 0) && !seen.statuses[0]);
    assert(seen.paths[1].endpoint == 2 && seen.paths[1].cluster == 6 && seen.statuses[1] == 0x7F);

    // a command's response with fields, and one with only a status
    static immutable ubyte[29] response = [
        0x15, 0x28, 0x00, 0x36, 0x01, 0x15, 0x35, 0x00, 0x37, 0x00, 0x24, 0x00, 0x00, 0x24, 0x01, 0x30, 0x24, 0x02, 0x01, 0x18,
        0x35, 0x01, 0x24, 0x00, 0x00, 0x18, 0x18, 0x18, 0x18,
    ];
    uint answer;
    const(ubyte)[] fields;
    static immutable ubyte[1] end = [0x18];
    ubyte[30] whole = void;
    whole[0 .. 29] = response;
    whole[29] = end[0];
    assert(read_response(whole, true, Path(0, 0x30, 0), answer, fields) == 0);
    assert(answer == 1 && fields == response[22 .. 25]);
    assert(read_response(whole, true, Path(1, 0x30, 0), answer, fields) == status_failure);
    assert(read_response(whole, true, Path(0, 0x31, 0), answer, fields) == status_failure);
    static immutable ubyte[27] refused = [
        0x15, 0x36, 0x01, 0x15, 0x35, 0x01, 0x37, 0x00, 0x24, 0x00, 0x01, 0x24, 0x01, 0x06, 0x24, 0x02, 0x02, 0x18,
        0x35, 0x01, 0x24, 0x00, 0x81, 0x18, 0x18, 0x18, 0x18,
    ];
    ubyte[28] whole2 = void;
    whole2[0 .. 27] = refused;
    whole2[27] = 0x18;
    assert(read_response(whole2, true, Path(1, 6, 2), answer, fields) == 0x81 && !fields.length);
    assert(read_response(whole2, true, Path(1, 6, 1), answer, fields) == status_failure);
    // a write response cut short is a failure
    assert(read_response(whole2[0 .. 20], false, Path(1, 6, 2), answer, fields) == status_failure);

    assert(Path(1, 6).covers(Path(1, 6, 0)) && Path().covers(Path(1, 6, 0)) && !Path(1, 6, 1).covers(Path(1, 6, 0)) && !Path(2).covers(Path(1, 6, 0)));
}
