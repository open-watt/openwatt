module tools.protobuf.parse;

import tools.protobuf;
import urt.array;
import urt.string;
import urt.conv;

nothrow:

// This parser is designed to run as CTFE.

alias ImportHandler = string delegate(string filename) nothrow;

struct ProtoSpec
{
    uint syntax; // "proto2/proto3"
    ProtoService[] services;
    ProtoMessage[] messages;
    ProtoEnum[] enums;
}

struct ProtoService
{
    string name;
    ProtoRPC[] rpcs;
}

struct ProtoMessage
{
    string name;
    ProtoOption[] opts;
    ProtoField[] fields;
}

struct ProtoEnum
{
    struct Member
    {
        string key;
        ProtoValue value;
        ProtoOption[] opts;
    }

    string name;
    ProtoOption[] opts;
    Member[] members;
}

struct ProtoOption
{
    string id;
    ProtoValue value;
}

struct ProtoRPC
{
    string name;
    string call_msg;
    string ret_msg;
    ProtoOption[] opts;
}

struct ProtoField
{
    string type;
    string name;
    ProtoOption[] opts;
    bool repeated;
    bool optional;
    ubyte oneof;
    ubyte reserved;
    uint id;
    ubyte wire_type;
    ushort logical_type;
}

struct ProtoValue
{
    enum Type
    {
        Bool,
        Int,
        Float,
        String,
        Identifier,
    }

    Type type;
    union
    {
        long i;
        double f;
        string s;
    }
}


ProtoSpec load_proto(const(char)[] path, const(char)[] filename) nothrow
{
    import urt.file;
    import urt.mem;

    void[] file = load_file(path ~ filename);
    assert(file, "Failed to load proto file: " ~ path ~ filename);
    scope(exit) { free(file); }
    return parse_proto(cast(string)file, null);
}

ProtoSpec parse_proto(string data, ImportHandler import_handler) nothrow
{
    ProtoSpec proto;
    parse(proto, data, import_handler);

    foreach (ref msg; proto.messages)
    {
    outer: foreach (ref f; msg.fields)
    {
        if (f.reserved > 0)
            continue;

        if (const(TypeInfo)* info = get_type_info(f.type))
        {
            f.wire_type = info.wire_type;
            f.logical_type = info.logical_type;
            continue;
        }

        foreach (ref e; proto.enums)
        {
            if (e.name == f.type)
            {
                f.wire_type = WireType.varint;
                f.logical_type = LogicalType.enum_;
                continue outer;
            }
        }

        foreach (ref m; proto.messages)
        {
            if (m.name == f.type)
            {
                f.wire_type = WireType.length_delimited;
                f.logical_type = LogicalType.message;
                continue outer;
            }
        }

        assert(false, "Unknown type: " ~ f.type);
    }
    }
    return proto;
}

void parse(ref ProtoSpec proto, string data, ImportHandler import_handler)
{
    while (true)
    {
        data.seek_next_token();
        if (data.empty())
            break;

        if (data.startsWith("syntax"))
        {
            data = data[6..$];
            data.expect('=');
            auto syntax = data.take_string();
            data.expect(';');

            if (syntax == "proto2")
                proto.syntax = 2;
            else if (syntax == "proto3")
                proto.syntax = 3;
            else
                assert(false, "Unknown syntax");
        }
        else if (data.startsWith("import"))
        {
            data = data[6..$];
            auto filename = data.take_string();
            data.expect(';');

            if (import_handler)
            {
                string file = import_handler(filename);
                parse(proto, file, import_handler);
            }
        }
        else
        {
            data.seek_next_token();
            if (data.startsWith("service"))
                proto.services ~= data.parse_service();
            else if (data.startsWith("message"))
                proto.messages ~= data.parse_message();
            else
                proto.enums ~= data.parse_enum();
        }
    }
}

ProtoRPC parse_rpc(ref string data)
{
    data.seek_next_token();
    if (!data.startsWith("rpc"))
        assert(false, "Expected 'rpc'");
    data = data[3..$];
    ProtoRPC r;
    r.name = data.take_identifier();
    data.expect('(');
    r.call_msg = data.take_identifier();
    data.expect(')');
    data.expect("returns");
    data.expect('(');
    r.ret_msg = data.take_identifier();
    data.expect(')');
    data.expect('{');
    while (!data.check('}'))
        r.opts ~= data.parse_option(true);
    return r;
}

ProtoService parse_service(ref string data)
{
    data.seek_next_token();
    if (!data.startsWith("service"))
        assert(false, "Expected 'service'");
    data = data[7..$];
    ProtoService r;
    r.name = data.take_identifier();
    data.expect('{');
    while (!data.check('}'))
        r.rpcs ~= data.parse_rpc();
    return r;
}

ProtoMessage parse_message(ref string data)
{
    data.seek_next_token();
    if (!data.startsWith("message"))
        assert(false, "Expected 'message'");
    data = data[7..$];
    ProtoMessage r;
    ubyte oneofs;
    r.name = data.take_identifier();
    data.expect('{');
    while (!data.check('}'))
    {
        if (data.starts_with_keyword("option", true))
            r.opts ~= data.parse_option(true);
        else if (data.starts_with_keyword("oneof"))
        {
            data.expect("oneof");
            data.take_identifier();
            data.expect('{');
            ++oneofs;
            while (!data.check('}'))
            {
                ProtoField field = data.parse_field();
                field.optional = true;
                field.oneof = oneofs;
                r.fields ~= field;
            }
        }
        else
            r.fields ~= data.parse_field();
    }
    return r;
}

ProtoEnum parse_enum(ref string data)
{
    data.seek_next_token();
    if (!data.startsWith("enum"))
        assert(false, "Expected 'enum'");
    data = data[4..$];
    ProtoEnum r;
    r.name = data.take_identifier();
    data.expect('{');
    while (!data.check('}'))
    {
        if (data.starts_with_keyword("option", true))
            r.opts ~= data.parse_option(true);
        else
        {
            r.members ~= ProtoEnum.Member(); // TODO: handle non-int values
            ref ProtoEnum.Member m = r.members[$-1];
            m.key = data.take_identifier();
            data.expect('=');
            m.value = data.parse_value(); // TODO: this can be a number, string, or enum value
            if (data.check('['))
            {
                bool first = true;
                while (!data.check(']'))
                {
                    if (first)
                        first = false;
                    else
                        data.expect(',');
                    m.opts ~= data.parse_option(false);
                }
            }
            data.expect(';');
        }
    }
    return r;
}

ProtoOption parse_option(ref string data, bool statement)
{
    if (statement)
    {
        data.seek_next_token();
        if (!data.starts_with_keyword("option", true))
            assert(false, "Expected 'option'");
        data = data[6..$];
    }
    ProtoOption r;
    if (data.check('('))
    {
        r.id = data.take_identifier();
        data.expect(')');
    }
    else
        r.id = data.take_identifier();
    data.expect('=');
    r.value = data.parse_value();
    if (statement)
        data.expect(';');
    return r;
}

ProtoField parse_field(ref string data)
{
    ProtoField r;
    data.seek_next_token();
    if (data.startsWith("repeated"))
    {
        r.repeated = true;
        data = data[8..$];
        data.expect_whitespace();
    }
    data.seek_next_token();
    if (data.startsWith("optional"))
    {
        r.optional = true;
        data = data[8..$];
        data.expect_whitespace();
    }
    data.seek_next_token();
    if (data.startsWith("reserved"))
    {
        data = data[8..$];
        data.expect_whitespace();
        r.reserved = cast(ubyte)data.take_int();
    }
    else
    {
        r.type = data.take_identifier();
        r.name = data.take_identifier();
        data.expect('=');
        long id = data.take_int();
        if (!valid_field_id(id))
            assert(false, "Invalid field number");
        r.id = cast(uint)id;
        if (data.check('['))
        {
            bool first = true;
            while (!data.check(']'))
            {
                if (first)
                    first = false;
                else
                    data.expect(',');
                r.opts ~= data.parse_option(false);
            }
        }
    }
    data.expect(';');
    return r;
}

private bool valid_field_id(long id) pure nothrow @nogc
    => id >= 1 && id <= max_field_id && (id < 19_000 || id > 19_999);

ProtoValue parse_value(ref string data)
{
    data.seek_next_token();
    if (data.empty())
        assert(false, "Unexpected end of input");
    if (data[0] == '+' || data[0] == '-' || data[0].is_numeric)
    {
        size_t i = 0;
        if (data[0] == '+' || data[0] == '-')
            ++i;
        bool is_float = false;
        while (i < data.length)
        {
            if (data[i] == '.' && !is_float)
                is_float = true;
            else if (!data[i].is_numeric)
                break;
            ++i;
        }
        auto num_str = data[0..i];
        data = data[i..$];
        if (is_float)
            return ProtoValue(type: ProtoValue.Type.Float, f: num_str.parse_float());
        else
            return ProtoValue(type: ProtoValue.Type.Int, i: num_str.parse_int());
    }
    else if (data[0] == '"')
    {
        auto str = data.take_string();
        return ProtoValue(type: ProtoValue.Type.String, s: str);
    }
    else if (data.startsWith("true"))
    {
        data = data[4..$];
        return ProtoValue(type: ProtoValue.Type.Bool, i: 1);
    }
    else if (data.startsWith("false"))
    {
        data = data[5..$];
        return ProtoValue(type: ProtoValue.Type.Bool, i: 0);
    }
    else
    {
        auto id = data.take_identifier();
        return ProtoValue(type: ProtoValue.Type.Identifier, s: id);
    }
}


void seek_next_token(ref string data)
{
    while (!data.empty)
    {
        data = data.trimFront;
        if (data.length >= 2 && data[0..2] == "//")
        {
            auto idx = data.findFirst('\n');
            data = data[idx..$];
        }
        else if (data.length >= 2 && data[0..2] == "/*")
        {
            auto idx = data.findFirst("*/");
            if (idx < data.length)
                idx += 2;
            data = data[idx..$];
        }
        else
            break;
    }
}

private bool starts_with_keyword(string data, string keyword, bool allow_parenthesis = false)
{
    data.seek_next_token();
    if (!data.startsWith(keyword))
        return false;
    if (data.length == keyword.length)
        return true;
    char next = data[keyword.length];
    return next.is_whitespace || (allow_parenthesis && next == '(');
}

void expect_whitespace(ref string data)
{
    if (data.empty || !data[0].is_whitespace)
        assert(false, "Expected whitespace");
    data = data[1..$];
}

void expect(ref string data, char token)
{
    data.seek_next_token();
    if (data.empty || data[0] != token)
        assert(false, "Expected token: " ~ token);
    data = data[1..$];
}

void expect(ref string data, string token)
{
    data.seek_next_token();
    if (!data.startsWith(token))
        assert(false, "Expected token");
    data = data[token.length..$];
}

bool check(ref string data, char token)
{
    data.seek_next_token();
    if (data.empty || data[0] != token)
        return false;
    data = data[1..$];
    return true;
}

bool check(ref string data, string token)
{
    data.seek_next_token();
    if (!data.startsWith(token))
        return false;
    data = data[token.length..$];
    return true;
}

long take_int(ref string data)
{
    data.seek_next_token();
    size_t taken;
    long i = data.parse_int(&taken);
    if (taken == 0)
        assert(false, "Expected integer");
    data = data[taken..$];
    return i;
}

string take_string(ref string data)
{
    data.seek_next_token();
    if (data.empty || (data[0] != '"'))
        assert(false, "Expected string");
    size_t i = 1;
    while (i < data.length)
    {
        if (data[i] == '\\')
            i += 2;
        else if (data[i] == '"')
            break;
        else
            ++i;
    }
    if (i >= data.length)
        assert(false, "Unterminated string");
    string result = data[1..i];
    data = data[i + 1..$];
    return result;
}

string take_identifier(ref string data)
{
    data.seek_next_token();
    if (data.empty || !(data[0].is_alpha || data[0] == '_'))
        assert(false, "Invalid identifier");
    size_t i = 1;
    for (; i < data.length; ++i)
    {
        if (!data[i].is_alpha_numeric && data[i] != '_')
            break;
    }
    return data.takeFront(i);
}

string generate_enum(ref const ProtoEnum e)
{
    string result = "enum " ~ e.name ~ " {\n";
    foreach (ref member; e.members)
    {
        result ~= "  " ~ member.key ~ " = ";
        if (member.value.type == ProtoValue.Type.Int)
            result ~= to_string(member.value.i);
        else if (member.value.type == ProtoValue.Type.String)
            result ~= "\"" ~ member.value.s ~ "\"";
        else if (member.value.type == ProtoValue.Type.Bool)
            result ~= member.value.i != 0 ? "true" : "false";
        else if (member.value.type == ProtoValue.Type.Identifier)
            assert(false, "TODO: handle this case");
        else
            assert(false, "Invalid enum value type");
        result ~= ",\n";
    }
    result ~= "}\n\n";
    return result;
}

string generate_message(ref const ProtoMessage msg, uint syntax)
{
    string result = "struct " ~ msg.name ~ " {\n  enum syntax = " ~ syntax.to_string() ~ ";\n";
    foreach (ref opt; msg.opts)
        if (opt.id == "id")
            result ~= "  enum id = " ~ opt.value.i.to_string() ~ ";\n";
    result ~= "  this(this) @disable;\n";
    foreach (ref field; msg.fields)
        if (!field.reserved)
            result ~= "  @FieldInfo(" ~ field.id.to_string() ~ ", " ~ field.wire_type.to_string() ~ ", " ~ field.logical_type.to_string() ~ ", " ~ field.oneof.to_string() ~ ") " ~
            make_type_for(field) ~ " " ~ field.name ~ ";\n";
    result ~= "}\n\n";
    return result;
}

string to_string(long value)
{
    if (value == 0)
        return "0";
    char[20] buf; // enough for 64-bit integers
    size_t i = buf.length;
    ulong u = value < 0 ? -value : value;
    while (u != 0)
    {
        buf[--i] = '0' + (u % 10);
        u /= 10;
    }
    if (i < 0)
        buf[--i] = '-';
    return buf[i..$].idup;
}

enum LogicalType : ubyte
{
    none = 0,
    bool_,
    int32,
    int64,
    uint32,
    uint64,
    float32,
    float64,
    string,
    bytes,
    enum_,
    message
}

struct TypeInfo
{
    WireType wire_type;
    LogicalType logical_type;
}

private struct NamedTypeInfo
{
    string name;
    TypeInfo info;
}

private immutable NamedTypeInfo[15] type_infos = [
    NamedTypeInfo("bool", TypeInfo(WireType.varint, LogicalType.bool_)),
    NamedTypeInfo("uint32", TypeInfo(WireType.varint, LogicalType.uint32)),
    NamedTypeInfo("uint64", TypeInfo(WireType.varint, LogicalType.uint64)),
    NamedTypeInfo("sint32", TypeInfo(WireType.zigzag, LogicalType.int32)),
    NamedTypeInfo("sint64", TypeInfo(WireType.zigzag, LogicalType.int64)),
    NamedTypeInfo("int32", TypeInfo(WireType.varint, LogicalType.int32)),
    NamedTypeInfo("int64", TypeInfo(WireType.varint, LogicalType.int64)),
    NamedTypeInfo("fixed32", TypeInfo(WireType.fixed32, LogicalType.uint32)),
    NamedTypeInfo("fixed64", TypeInfo(WireType.fixed64, LogicalType.uint64)),
    NamedTypeInfo("sfixed32", TypeInfo(WireType.fixed32, LogicalType.int32)),
    NamedTypeInfo("sfixed64", TypeInfo(WireType.fixed64, LogicalType.int64)),
    NamedTypeInfo("float", TypeInfo(WireType.fixed32, LogicalType.float32)),
    NamedTypeInfo("double", TypeInfo(WireType.fixed64, LogicalType.float64)),
    NamedTypeInfo("string", TypeInfo(WireType.length_delimited, LogicalType.string)),
    NamedTypeInfo("bytes", TypeInfo(WireType.length_delimited, LogicalType.bytes)),
];

private const(TypeInfo)* get_type_info(string type)
{
    foreach (ref named; type_infos)
        if (type == named.name)
            return &named.info;
    return null;
}

enum string[10] type_names = [
    "void",
    "bool",
    "int",
    "long",
    "uint",
    "ulong",
    "float",
    "double",
    "String",
    "Array!ubyte"
];

string make_type_for(ref const ProtoField field)
{
    ubyte logical_type = field.logical_type & 0xF;
    string type_name;
    if (logical_type == LogicalType.enum_)
        type_name = field.type;
    else if (logical_type == LogicalType.message)
        type_name = field.type;
    else
    {
        type_name = type_names[logical_type];
        if (field.repeated)
            type_name = logical_type == LogicalType.bytes ? "Array!(Array!ubyte)" : "Array!" ~ type_name;
    }
    if (field.optional)
        type_name = "ProtoOptional!(" ~ type_name ~ ")";
    return type_name;
}

version (unittest)
{
    static assert("option (id) = 1;".starts_with_keyword("option", true));
    static assert(!"optional int64 count = 16;".starts_with_keyword("option", true));

    static assert(() {
        string data = "optional int64 count = 16;";
        ProtoField field = data.parse_field();
        field.logical_type = LogicalType.int64;
        return field.optional
            && field.id == 16
            && field.make_type_for() == "ProtoOptional!(long)";
    }());

    static assert(() {
        string data = "message M { int32 a = 1; oneof kind { int32 b = 2; int32 c = 3; } oneof other { int32 d = 4; } }";
        ProtoMessage message = data.parse_message();
        return message.fields.length == 4
            && !message.fields[0].optional && message.fields[0].oneof == 0
            && message.fields[1].optional && message.fields[1].oneof == 1
            && message.fields[2].oneof == 1 && message.fields[3].oneof == 2;
    }());

    static assert(!valid_field_id(0));
    static assert(!valid_field_id(-1));
    static assert(!valid_field_id(19_000));
    static assert(!valid_field_id(19_999));
    static assert(!valid_field_id(536_870_912));
    static assert(valid_field_id(1));
    static assert(valid_field_id(18_999));
    static assert(valid_field_id(20_000));
    static assert(valid_field_id(536_870_911));
}
