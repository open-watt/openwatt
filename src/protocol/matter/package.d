module protocol.matter;

version (matter):

import urt.array;
import urt.mem;
import urt.string;
import urt.variant;

import manager;
import manager.collection;
import manager.console.command;
import manager.console.session;
import manager.features : has;
import manager.plugin;

import protocol.matter.binding;
import protocol.matter.channel : IMOpcode, max_packet, Message;
import protocol.matter.controller;
import protocol.matter.im;
import protocol.matter.tlv;

nothrow @nogc:


struct MatterModule
{
    mixin DeclareStaticModule!"protocol.matter";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_collection!MatterController();
        g_app.console.register_collection!MatterNode();
        g_app.console.register_collection!MatterBinding();
        g_app.console.register_command!(read, "read")("/protocol/matter", cast(void*)null);
        g_app.console.register_command!(write, "write")("/protocol/matter", cast(void*)null);
        g_app.console.register_command!(invoke, "invoke")("/protocol/matter", cast(void*)null);
        static if (has!"adoption")
        {
            import manager.adoption : register_adoption_backend;
            import protocol.matter.adoption : matter_adoption;
            register_adoption_backend(matter_adoption);
        }
    }

    static void update()
    {
        Collection!MatterController().update_all();
        Collection!MatterNode().update_all();
    }

    // Leave out the attribute, the cluster or the endpoint to read them all.
    static MatterRequest read(Session session, MatterNode node, Nullable!ushort endpoint, Nullable!uint cluster, Nullable!uint attribute)
    {
        ubyte[64] payload = void;
        const Path path = Path(endpoint ? endpoint.value : any_endpoint, cluster ? cluster.value : any_id, attribute ? attribute.value : any_id);
        return start(session, node, IMOpcode.read, payload[0 .. write_read(payload, path)]);
    }

    static MatterRequest write(Session session, MatterNode node, ushort endpoint, uint cluster, uint attribute, ref const(Variant) value, Nullable!bool signed)
    {
        ubyte[512] encoded = void;
        TLVWriter w = TLVWriter(encoded);
        if (!put_variant(w, 2, value, signed && signed.value))
            return refuse(session);
        ubyte[600] payload = void;
        const Path path = Path(endpoint, cluster, attribute);
        return start(session, node, IMOpcode.write, payload[0 .. write_write(payload, path, encoded[0 .. w.length])]);
    }

    // The arguments without a name are the command's fields, in order.
    // Devices tell signed numbers from unsigned ones, and `signed` says that whole numbers are signed.
    static MatterRequest invoke(Session session, MatterNode node, ushort endpoint, uint cluster, uint command, Nullable!bool signed, const(Variant)[] args)
    {
        ubyte[512] encoded = void;
        TLVWriter w = TLVWriter(encoded);
        foreach (i, ref v; args)
        {
            if (!put_variant(w, cast(int)i, v, signed && signed.value))
                return refuse(session);
        }
        ubyte[600] payload = void;
        const Path path = Path(endpoint, cluster, command);
        return start(session, node, IMOpcode.invoke, payload[0 .. write_invoke(payload, path, encoded[0 .. w.length])]);
    }
}


private:

import urt.meta.nullable : Nullable;

MatterRequest refuse(Session session)
{
    session.write_line("The value is too long, or is not a number, a string, true, false or null");
    return null;
}

MatterRequest start(Session session, MatterNode node, IMOpcode opcode, const(ubyte)[] payload)
{
    if (!node.running)
    {
        session.write_line("The node is not connected");
        return null;
    }
    auto request = alloc!MatterRequest(session, node, opcode);
    node.request(opcode, payload, &request.on_reply);
    return request;
}

bool put_variant(ref TLVWriter w, int tag, ref const Variant value, bool signed)
{
    if (value.isNull)
        w.null_(tag);
    else if (value.isBool)
        w.flag(tag, value.asBool);
    else if (value.isUlong && !(signed && value.isLong))
        w.unsigned(tag, value.asUlong);
    else if (value.isLong)
        w.signed(tag, value.asLong);
    else if (value.isNumber)
        w.float32(tag, value.asFloat);
    else if (value.isString)
        w.text(tag, value.asString);
    else
        return false;
    return !w.failed;
}

final class MatterRequest : CommandState
{
nothrow @nogc:

    this(Session session, MatterNode node, IMOpcode opcode)
    {
        super(session, null);
        _node = node;
        _opcode = opcode;
    }

    ~this() {}

    override CommandCompletionState update()
        => _state;

    override void request_cancel()
    {
        if (_state != CommandCompletionState.in_progress)
            return;
        if (auto node = _node.get)
            node.forget(&on_reply);
        _state = CommandCompletionState.cancelled;
    }

private:
    import manager.base : ObjectRef;

    ObjectRef!MatterNode _node;
    IMOpcode _opcode;
    CommandCompletionState _state = CommandCompletionState.in_progress;

    void on_reply(const(Message)* message, bool done)
    {
        ubyte status = status_failure;
        if (!message)
            session.write_line("The node does not answer");
        else if (message.opcode == IMOpcode.status)
            print_status(status = read_status(message.payload));
        else if (_opcode == IMOpcode.read)
        {
            read_report(message.payload, &print_value);
            status = 0;
        }
        else
        {
            Path path;
            const(ubyte)[] fields;
            status = read_response(message.payload, _opcode == IMOpcode.invoke, path, fields);
            print_status(status);
            if (fields.length)
            {
                MutableString!0 text;
                append_members(text, fields, 0);
                session.write_line(text[]);
            }
        }
        if (done)
            _state = status ? CommandCompletionState.error : CommandCompletionState.finished;
    }

    void print_status(ubyte status)
    {
        if (status)
            session.writef("The node refused with status {0,02x}\n", status);
    }

    void print_value(ref const Path path, const(TLVReader)* value, ubyte status)
    {
        MutableString!0 text;
        text.append_format("{0}/{1,04x}/{2,04x} = ", path.endpoint, path.cluster, path.id);
        if (value)
            append_value(text, *value, 0);
        else
            text.append_format("status {0,02x}", status);
        session.write_line(text[]);
    }
}

void append_value(ref MutableString!0 line, ref const TLVReader value, uint depth)
{
    switch (value.type) with (TLVType)
    {
        case signed:
            line.append(long(value.value));
            break;
        case unsigned:
            line.append(value.value);
            break;
        case float32:
            const uint bits = cast(uint)value.value;
            line.append(*cast(const(float)*)&bits);
            break;
        case float64:
            line.append(*cast(const(double)*)&value.value);
            break;
        case false_:
            line ~= "false";
            break;
        case true_:
            line ~= "true";
            break;
        case text:
            line.append('"', cast(const(char)[])value.bytes, '"');
            break;
        case bytes:
            line.append(cast(const(void)[])value.bytes);
            break;
        case null_:
            line ~= "null";
            break;
        default:
            append_members(line, value.bytes, depth);
            break;
    }
}

void append_members(ref MutableString!0 line, const(ubyte)[] members, uint depth)
{
    // a device could nest these as deep as a packet has bytes
    if (depth > 8)
    {
        line ~= "...";
        return;
    }
    line ~= '{';
    TLVReader r = TLVReader(members);
    const(char)[] separator;
    while (r.next())
    {
        line ~= separator;
        separator = ", ";
        if (r.tag >= 0)
            line.append(r.tag, ": ");
        append_value(line, r, depth + 1);
    }
    line ~= '}';
}
