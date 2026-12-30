module protocol.http.binding;

version (http_binding):

import urt.array;
import urt.conv;
import urt.format.json;
import urt.lifetime;
import urt.log;
import urt.mem;
import urt.mem.temp;
import urt.meta : AliasSeq;
import urt.meta.enuminfo : enum_from_key;
import urt.string;
import urt.time;
import urt.variant;

import manager;
import manager.base;
import manager.binding;
import manager.collection;
import manager.config : ConfItem;
import manager.device;
import manager.element;
import manager.expression;
import manager.profile;
import manager.sample;
import manager.plugin;
import manager.sample.spec : stream_le_context;
import manager.series;

import protocol.http.client;
import protocol.http.message : HTTPMessage, HTTPMethod, HTTPParam;

//version = DebugHTTPClientBinding;

nothrow @nogc:


__gshared uint http_section_kind;
__gshared uint http_requests_kind;

struct HTTPRequestDesc
{
pure nothrow @nogc:

    enum FormatType : ubyte
    {
        none, // no body formatting
        json, // JSON body template with {key}/{value} expansion
        form, // key=val&key=val body template with {key}/{value}
    }

    enum ParseMode : ubyte
    {
        json,  // walk the response by element paths
        regex, // element identifier is a capture pattern
        none,  // do not parse the response
    }

    const(char)[] get_name(ref const(Profile) profile) const
        => profile.get_section_string(_name);

    const(char)[] get_path(ref const(Profile) profile) const
        => profile.get_section_string(_path);

    const(char)[] get_body_template(ref const(Profile) profile) const
        => profile.get_section_string(_body_template);

    const(char)[] get_parse_template(ref const(Profile) profile) const
        => profile.get_section_string(_parse_template);

    const(char)[] get_root_path(ref const(Profile) profile) const
        => profile.get_section_string(_root_path);

    const(char)[] get_success_expr(ref const(Profile) profile) const
        => profile.get_section_string(_success_expr);

    FormatType format_type;
    HTTPMethod method;
    ParseMode parse_mode;

private:
    ushort _name;
    ushort _path;
    ushort _body_template;
    ushort _parse_template;
    ushort _root_path;
    ushort _success_expr;
}

struct HTTPElementDesc
{
pure nothrow @nogc:
    const(char)[] get_identifier(ref const(Profile) profile) const
        => profile.get_section_string(_identifier);

    const(char)[] get_write_key(ref const(Profile) profile) const
        => profile.get_section_string(_write_key);

    const(char)[] get_response_path(ref const(Profile) profile) const
        => profile.get_section_string(_response_path);

    ushort request_index;
    ushort write_request_index;
    ushort desc = ushort.max;
    bool identifier_quoted;

private:
    ushort _identifier;
    ushort _write_key;
    ushort _response_path;
}

struct HTTPBindingModule
{
    mixin DeclareStaticModule!"http.binding";
    static __gshared HTTPBindingModule module_state;
nothrow @nogc:

    void init()
    {
        http_section_kind = register_profile_section("http", &this);
        http_requests_kind = register_profile_root_section("requests", &this);
        g_app.console.register_collection!HTTPClientBinding();
    }

    uint element_size(uint)
        => cast(uint)HTTPElementDesc.sizeof;

    void count_element(uint, ref const ConfItem item, ref ProfileSize size)
    {
        const(char)[] tail = item.value;
        tail.split!','.unQuote;
        size.add_string(tail.split!','.unQuote);

        foreach (ref sub; item.sub_items)
        {
            if (sub.name == "write")
            {
                tail = sub.value;
                tail.split!','.unQuote;
                size.add_string(tail.split!','.unQuote);
            }
            else if (sub.name == "response")
                size.add_string(sub.value.unQuote);
        }
    }

    bool parse_element(uint, ref const ConfItem item, void[] slot, ref ProfileBuilder b)
    {
        HTTPElementDesc* http = cast(HTTPElementDesc*)slot.ptr;
        *http = HTTPElementDesc.init;

        const(char)[] tail = item.value;
        const(char)[] request_name = tail.split!','.unQuote;
        const(char)[] raw_identifier = tail.split!',';
        http.identifier_quoted = raw_identifier.length >= 2 &&
                                 raw_identifier[0] == '"' && raw_identifier[$ - 1] == '"';
        http._identifier = b.add_string(raw_identifier.unQuote);

        const(char)[] type = tail.split!','.unQuote;
        const(char)[] following = tail.split!','.unQuote;

        http.write_request_index = ushort.max;
        http.request_index = find_request_index(*b.profile, request_name);
        if (http.request_index == ushort.max && !request_name.empty)
            writeWarning("Unknown request '", request_name, "' for http element: ", b.element_id);

        ubyte ignored_span;
        if (!b.compile_value(type, following, stream_le_context, http.desc, ignored_span))
            return false;

        foreach (ref sub; item.sub_items)
        {
            if (sub.name == "write")
            {
                const(char)[] write = sub.value;
                const(char)[] write_request = write.split!','.unQuote;
                const(char)[] write_key = write.split!','.unQuote;

                http.write_request_index = find_request_index(*b.profile, write_request);
                if (http.write_request_index == ushort.max)
                    writeWarning("Unknown write request '", write_request, "' for http element: ", b.element_id);
                if (!write_key.empty)
                    http._write_key = b.add_string(write_key);
            }
            else if (sub.name == "response")
                http._response_path = b.add_string(sub.value.unQuote);
        }

        bool has_read = http.request_index != ushort.max;
        bool has_write = http.write_request_index != ushort.max;
        if (has_read && has_write)
            b.access(manager.profile.Access.read_write);
        else if (has_write)
            b.access(manager.profile.Access.write);
        else
            b.access(manager.profile.Access.read);
        return true;
    }

    uint size_root(uint, ref const ConfItem item, ref ProfileSize size)
    {
        foreach (ref request; item.sub_items)
        {
            if (request.name != "request")
                continue;

            const(char)[] tail = request.value;
            size.add_string(tail.split!','.unQuote);
            tail.split!','.unQuote;
            size.add_string(tail.split!','.unQuote);

            foreach (ref sub; request.sub_items)
            {
                switch (sub.name)
                {
                    case "success":
                        size.add_string(sub.value);
                        break;
                    case "root":
                    case "parse":
                        size.add_string(sub.value.unQuote);
                        break;
                    case "format":
                        const(char)[] format = sub.value;
                        format.split!','.unQuote;
                        size.add_string(format.unQuote);
                        break;
                    default:
                        break;
                }
            }
        }
        return cast(uint)(ushort.sizeof + item.sub_items.length * HTTPRequestDesc.sizeof);
    }

    bool parse_root(uint, ref const ConfItem item, void[] slot, ref ProfileBuilder b)
    {
        ushort* count = cast(ushort*)slot.ptr;
        *count = 0;
        HTTPRequestDesc[] requests = mutable_requests(slot);

        requests_loop: foreach (ref request; item.sub_items)
        {
            if (request.name != "request")
            {
                writeWarning("Expected 'request:' in requests block, got: ", request.name);
                continue;
            }

            const(char)[] tail = request.value;
            const(char)[] name = tail.split!','.unQuote;
            auto method = enum_from_key!HTTPMethod(tail.split!','.unQuote);
            if (method == null)
            {
                writeWarning("Unknown HTTP method in request '", name, "'");
                continue;
            }
            const(char)[] path = tail.split!','.unQuote;

            const(char)[] success_expr, root_path, parse_template, body_template;
            HTTPRequestDesc.FormatType format_type;
            HTTPRequestDesc.ParseMode parse_mode;

            foreach (ref sub; request.sub_items)
            {
                switch (sub.name)
                {
                    case "success":
                        success_expr = sub.value;
                        break;
                    case "root":
                        root_path = sub.value.unQuote;
                        break;
                    case "parse":
                        const(char)[] parse_tail = sub.value;
                        const(char)[] parse_type = parse_tail.split!','.unQuote;
                        if (parse_type == "regex")
                            parse_mode = HTTPRequestDesc.ParseMode.regex;
                        else if (parse_type == "none")
                            parse_mode = HTTPRequestDesc.ParseMode.none;
                        else if (parse_type == "json")
                            parse_template = parse_tail.unQuote;
                        else
                            parse_template = sub.value.unQuote;
                        break;
                    case "format":
                        const(char)[] format = sub.value;
                        const(char)[] format_type_name = format.split!','.unQuote;
                        if (format_type_name == "json")
                            format_type = HTTPRequestDesc.FormatType.json;
                        else if (format_type_name == "form")
                            format_type = HTTPRequestDesc.FormatType.form;
                        else
                        {
                            writeWarning("Unknown format type '", format_type_name, "' in request '", name, "'");
                            continue requests_loop;
                        }
                        body_template = format.unQuote;
                        break;
                    default:
                        writeWarning("Unknown sub-item '", sub.name, "' in request '", name, "'");
                        continue requests_loop;
                }
            }

            ref HTTPRequestDesc desc = requests[(*count)++];
            desc = HTTPRequestDesc.init;
            desc.method = *method;
            desc.format_type = format_type;
            desc.parse_mode = parse_mode;
            desc._name = b.add_string(name);
            desc._path = b.add_string(path);
            desc._success_expr = b.add_string(success_expr);
            desc._root_path = b.add_string(root_path);
            desc._parse_template = b.add_string(parse_template);
            desc._body_template = b.add_string(body_template);
        }
        return true;
    }
}

const(HTTPRequestDesc)[] get_http_requests(ref const Profile profile)
{
    const(void)[] root = profile.get_root_section(http_requests_kind);
    if (root.length < ushort.sizeof)
        return null;
    ushort count = *cast(const(ushort)*)root.ptr;
    return (cast(const(HTTPRequestDesc)*)(cast(const(ubyte)*)root.ptr + ushort.sizeof))[0 .. count];
}

ref const(HTTPRequestDesc) get_http_request(ref const Profile profile, size_t index)
{
    const(HTTPRequestDesc)[] requests = get_http_requests(profile);
    assert(index < requests.length, "HTTP request index out of range");
    return requests[index];
}


struct HTTPSampleElement
{
    Element* element;
    SampleDesc desc;
    ushort http_index;
    ushort sample_time_ms;
    MonoTime last_sample;
    bool sampled; // for constant elements: true after first sample
}

struct RequestState
{
    String resolved_path;
    String resolved_body_template;
    Expression* success_expr;
    String resolved_root_path;
    String resolved_parse_template;
    ushort request_index;
    ushort min_sample_ms;
    MonoTime last_request;
    bool in_flight;
    bool write_dirty; // an element with a write: binding to this request changed
    bool is_batch;    // plural {keys}/{values} found in path or body template
    bool has_substitutions; // any {key}/{value}/{keys}/{values} present
    bool has_constant; // a constant/configuration element needs a one-shot fetch
    ushort[4] sub_offsets = ushort.max;

pure nothrow @nogc:
    ref ushort path_key_offset() => sub_offsets[0];
    ref ushort body_key_offset() => sub_offsets[1];
    ref ushort path_val_offset() => sub_offsets[2];
    ref ushort body_val_offset() => sub_offsets[3];
}

final class HTTPClientBinding : ProfileBinding
{
    alias Properties = AliasSeq!(Prop!("client", client),
                                 Prop!("profile", profile),
                                 Prop!("model", model));
nothrow @nogc:

    ~this() {}

    enum type_name = "http-client-binding";
    enum path = "/binding/http/client";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!HTTPClientBinding, id, flags);
    }

    final inout(HTTPClient) client() inout pure
        => _client.get;
    final void client(HTTPClient value)
    {
        if (_client.refers_to(value))
            return;
        if (_subscribed)
        {
            _client.unsubscribe(&state_change);
            _subscribed = false;
        }
        _client = value;
        mark_set!(typeof(this), "client")();
        restart();
    }

    final ref const(String) profile() const pure
        => _profile_name;
    final void profile(String value)
    {
        if (value == _profile_name)
            return;
        _profile_name = value.move;
        mark_set!(typeof(this), "profile")();
        restart();
    }

    final ref const(String) model() const pure
        => _model_name;
    final void model(String value)
    {
        if (value == _model_name)
            return;
        _model_name = value.move;
        mark_set!(typeof(this), "model")();
        restart();
    }

    final override bool validate() const pure
    {
        return _client.get !is null && !_profile_name.empty && !_device.empty;
    }

    override CompletionStatus startup()
    {
        CompletionStatus materialised = materialise();
        if (materialised != CompletionStatus.complete)
            return materialised;

        HTTPClient c = _client.get;
        if (!c || !c.running)
            return CompletionStatus.continue_;

        c.subscribe(&state_change);
        _subscribed = true;
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_subscribed)
        {
            _client.unsubscribe(&state_change);
            _subscribed = false;
        }
        // Unsubscribe element write-back delegates before super.shutdown releases the profile
        if (_profile_data)
        {
            foreach (ref se; _elements[])
            {
                ref const HTTPElementDesc http = _profile_data.get_section!HTTPElementDesc(http_section_kind, se.http_index);
                if (http.write_request_index != ushort.max)
                    se.element.unsubscribe(&on_element_change);
            }
        }
        _elements.clear();
        foreach (ref rs; _request_states[])
        {
            if (rs.success_expr)
                free_expression(rs.success_expr);
        }
        _request_states.clear();
        _in_flight_head = 0;
        _in_flight_count = 0;
        return super.shutdown();
    }

protected:
    final override const(char)[] profile_name() const pure
        => _profile_name[];
    final override const(char)[] model_name() const pure
        => _model_name[];

    final override FormatId add_handler(Device device, Element* e, ref const ElementDesc desc, ubyte)
    {
        if (desc.kind != http_section_kind)
            return FormatId.invalid;
        ref const HTTPElementDesc http = _profile_data.get_section!HTTPElementDesc(http_section_kind, desc.element);

        const(char)[][32] names = void, values = void;
        size_t n = 0;
        foreach (kvp; _params)
        {
            if (n >= names.length)
                break;
            names[n] = kvp.key[];
            values[n] = kvp.value[];
            ++n;
        }
        return add_element(e, desc, http, names[0 .. n], values[0 .. n]);
    }

    final FormatId add_element(Element* element, ref const ElementDesc desc,
                               ref const HTTPElementDesc http_desc,
                               const(char)[][] param_names, const(char)[][] param_values)
    {
        if (http_desc.desc == ushort.max)
            return FormatId.invalid;
        SampleDesc sample_desc = desc_by_index(http_desc.desc);

        HTTPSampleElement* e = &_elements.pushBack();
        e.element = element;
        e.desc = sample_desc;
        e.http_index = cast(ushort)desc.element;

        switch (desc.update_frequency)
        {
            case Frequency.realtime:       e.sample_time_ms = 400;        break;
            case Frequency.high:           e.sample_time_ms = 1_000;      break;
            case Frequency.medium:         e.sample_time_ms = 10_000;     break;
            case Frequency.low:            e.sample_time_ms = 60_000;     break;
            case Frequency.constant:       e.sample_time_ms = 0;          break;
            case Frequency.configuration:  e.sample_time_ms = 0;          break;
            case Frequency.on_demand:      e.sample_time_ms = ushort.max; break;
            default: assert(false);
        }

        if (http_desc.request_index != ushort.max)
            build_request_state(http_desc.request_index, e.sample_time_ms, param_names, param_values);
        if (http_desc.write_request_index != ushort.max)
        {
            build_request_state(http_desc.write_request_index, ushort.max, param_names, param_values);
            element.subscribe(&on_element_change);
        }
        return sample_desc.format;
    }

    void on_element_change(ref const SampleUpdate update)
    {
        if (_self_write)
            return; // don't write back values we just read from the response

        foreach (ref se; _elements[])
        {
            if (se.element !is update.element)
                continue;

            ref const HTTPElementDesc http = _profile_data.get_section!HTTPElementDesc(http_section_kind, se.http_index);
            if (http.write_request_index == ushort.max)
                continue;

            foreach (ref rs; _request_states[])
            {
                if (rs.request_index == http.write_request_index)
                {
                    rs.write_dirty = true;
                    break;
                }
            }
            break;
        }
    }

    final override void update()
    {
        HTTPClient c = _client.get;
        if (!c)
            return;

        MonoTime now = getTime();

        foreach (ref rs; _request_states[])
        {
            if (rs.in_flight)
                continue;

            if (rs.write_dirty)
            {
                send_request(rs, now, true);
                continue;
            }

            if (rs.min_sample_ms == ushort.max)
            {
                if (rs.has_constant && rs.last_request == MonoTime.init)
                    send_request(rs, now, false);
                continue;
            }

            long elapsed_ms = (now - rs.last_request).as!"msecs";
            if (elapsed_ms < rs.min_sample_ms && rs.last_request != MonoTime.init)
                continue;

            send_request(rs, now, false);
        }
    }

private:
    ObjectRef!HTTPClient _client;
    String _profile_name;
    String _model_name;

    bool _subscribed;
    bool _self_write;

    Array!HTTPSampleElement _elements;
    Array!RequestState _request_states;

    void state_change(ActiveObject obj, StateSignal signal)
    {
        if (signal == StateSignal.offline)
        {
            set_device_online(false);
            restart();
        }
        else if (signal == StateSignal.destroyed)
            _subscribed = false;
    }

    // TODO: DELETE THIS QUEUE THING; IT'S A HACK, HTTPClient NEEDS TO RETURN A HANDLE
    ushort[16] _in_flight_queue;
    ubyte _in_flight_head;
    ubyte _in_flight_count;

    void build_request_state(ushort req_idx, ushort sample_ms, const(char)[][] param_names, const(char)[][] param_values)
    {
        foreach (ref rs; _request_states)
        {
            if (rs.request_index == req_idx)
            {
                if (sample_ms > 0 && sample_ms < rs.min_sample_ms)
                    rs.min_sample_ms = sample_ms;
                else if (sample_ms == 0)
                    rs.has_constant = true;
                return;
            }
        }

        ref const HTTPRequestDesc req = get_http_request(*_profile_data, req_idx);

        RequestState* rs = &_request_states.pushBack();
        rs.request_index = req_idx;
        rs.min_sample_ms = sample_ms > 0 ? sample_ms : ushort.max;
        rs.has_constant = sample_ms == 0;

        bool unclosed_token;
        bool has_singular, has_plural;
        int is_body = 0;
        const(char)[] missing_param;
        const(char)[] missing_use;
        const(char)[] current_use;

        bool find_substitute(const(char)[] param, out const(char)[] value)
        {
            foreach (i, v; param_names)
            {
                if (v[] != param[])
                    continue;
                value = param_values[i];
                return true;
            }
            return false;
        }

        const(char)[] get_substitute(size_t, const(char)[] param)
        {
            const(char)[] value;
            if (find_substitute(param, value))
                return value;
            if (missing_param is null)
            {
                missing_param = param;
                missing_use = current_use;
            }
            return null;
        }

        const(char)[] get_sub_with_kv(size_t offset, const(char)[] param)
        {
            const(char)[] value;
            if (find_substitute(param, value))
                return value;
            int is_val = 0;
            if (param[] == "key")
                has_singular = true;
            else if (param[] == "keys")
                has_plural = true;
            else if (param[] == "value")
                has_singular = true, is_val = 2;
            else if (param[] == "values")
                has_plural = true, is_val = 2;
            else
            {
                if (missing_param is null)
                {
                    missing_param = param;
                    missing_use = current_use;
                }
                return null;
            }
            ref ushort sub_offset = rs.sub_offsets[is_val | is_body];
            if (sub_offset != ushort.max)
                return null;
            sub_offset = cast(ushort)offset;
            return null;
        }

        MutableString!0 do_sub(const(char)[] text, scope const(char)[] delegate(size_t, const(char)[]) nothrow @nogc sub_fun)
        {
            auto subbed = substitute_parameters(text, sub_fun, unclosed_token);
            if (subbed[] == text[])
                return MutableString!0();
            return subbed;
        }

        current_use = "path";
        rs.resolved_path = String(do_sub(req.get_path(*_profile_data), &get_sub_with_kv));
        is_body = 1;
        current_use = "body template";
        rs.resolved_body_template = String(do_sub(req.get_body_template(*_profile_data), &get_sub_with_kv));
        current_use = "root path";
        rs.resolved_root_path = String(do_sub(req.get_root_path(*_profile_data), &get_substitute));
        current_use = "parse template";
        rs.resolved_parse_template = String(do_sub(req.get_parse_template(*_profile_data), &get_substitute));
        current_use = "success expression";
        auto success_expr = substitute_parameters(req.get_success_expr(*_profile_data), &get_substitute, unclosed_token);

        if (missing_param !is null || unclosed_token)
        {
            if (missing_param !is null)
                log.warning(name, ": HTTP request '", req.get_name(*_profile_data), "' ", missing_use,
                    " uses profile parameter '", missing_param, "', but it is not set");
            else
                log.warning("un-closed placeholder token in request '", req.get_name(*_profile_data), '\'');
            _request_states.popBack();
        }
        else if (has_singular && has_plural)
        {
            log.warning("request '", req.get_name(*_profile_data), "' mixes singular and plural placeholders");
            _request_states.popBack();
        }
        else
        {
            if (!success_expr.empty)
            {
                const(char)[] success_text = success_expr[];
                rs.success_expr = parse_expression(success_text);
                if (!rs.success_expr)
                    log.warning("failed to parse success expression '", success_text, "'");
            }

            rs.is_batch = has_plural;
            rs.has_substitutions = has_singular || has_plural;
        }
    }

    void send_request(ref RequestState rs, MonoTime now, bool is_write)
    {
        if (rs.in_flight)
            return;
        if (is_write)
            rs.write_dirty = false;

        if (rs.has_substitutions && !rs.is_batch)
        {
            // per-element request
            foreach (i, ref se; _elements[])
            {
                ref const HTTPElementDesc http = _profile_data.get_section!HTTPElementDesc(http_section_kind, se.http_index);
                ushort match_idx = is_write ? http.write_request_index : http.request_index;
                if (match_idx != rs.request_index)
                    continue;
                if (!element_is_due(se, now))
                    continue;
                send_batch(rs, now, is_write, (&se)[0..1]);

                // NOTE: just one per frame to mitigate flooding?
                // TODO: probably a bad strategy, the client should queue or dispatch many at once...?
                return;
            }
            return;
        }

        send_batch(rs, now, is_write, _elements[]);
    }

    void send_batch(ref RequestState rs, MonoTime now, bool is_write, HTTPSampleElement[] elements)
    {
        ref const HTTPRequestDesc req = get_http_request(*_profile_data, rs.request_index);

        const(char)[] path_tmpl = rs.resolved_path ? rs.resolved_path[] : req.get_path(*_profile_data);
        const(char)[] body_tmpl = rs.resolved_body_template ? rs.resolved_body_template[] : req.get_body_template(*_profile_data);

        Array!char merged_path;
        Array!char form_buf;
        Variant merged_body;
        bool first = true;

        if (rs.path_key_offset < ushort.max)
            merged_path = path_tmpl[0 .. rs.path_key_offset];
        else if (rs.path_val_offset < ushort.max)
            merged_path = path_tmpl[0 .. rs.path_val_offset];

        if (req.format_type == HTTPRequestDesc.FormatType.form)
        {
            if (rs.body_key_offset < ushort.max)
                form_buf = body_tmpl[0 .. rs.body_key_offset];
            else if (rs.body_val_offset < ushort.max)
                form_buf = body_tmpl[0 .. rs.body_val_offset];
        }

        foreach (ref se; elements)
        {
            ref const HTTPElementDesc http = _profile_data.get_section!HTTPElementDesc(http_section_kind, se.http_index);
            ushort match_idx = is_write ? http.write_request_index : http.request_index;
            if (match_idx != rs.request_index)
                continue;

            const(char)[] key = is_write ? http.get_write_key(*_profile_data) : null;
            if (key.empty)
                key = http.get_identifier(*_profile_data);
            const(char)[] value_str;

            void url_append(ref Array!char target, ushort key_offset, ushort val_offset, const(char)[] tmpl)
            {
                if (val_offset < ushort.max && !value_str)
                    value_str = format_element_value(se);

                if (val_offset == key_offset + 1 && tmpl[key_offset] == '=')
                {
                    // this is {key}={value} case...
                    target.append(first ? "" : "&", key, '=', value_str);
                }
                else if (key_offset < ushort.max || val_offset < ushort.max)
                {
                    assert(val_offset == ushort.max || elements.length == 1, "Only single element allowed with this path format");

                    // TODO: are there other grouped formats we should support?

                    if (key_offset < ushort.max)
                    {
                        target.append(first ? "" : ",", key);
                    }
                    if (val_offset < ushort.max)
                    {
                        if (key_offset < ushort.max)
                            target ~= tmpl[key_offset .. val_offset];
                        target ~= value_str;
                    }
                }
            }

            // append path elements
            url_append(merged_path, rs.path_key_offset, rs.path_val_offset, path_tmpl);

            // body aggregation
            if (req.format_type == HTTPRequestDesc.FormatType.form)
                url_append(form_buf, rs.body_key_offset, rs.body_val_offset, body_tmpl);
            else if (req.format_type == HTTPRequestDesc.FormatType.json)
            {
                if (rs.body_key_offset < ushort.max || rs.body_val_offset < ushort.max)
                {
                    Variant val = se.element.value;
                    char[256] json_val_buf = void;
                    ptrdiff_t json_len = write_json(val, json_val_buf[], true);
                    if (json_len <= 0)
                        continue;
                    const(char)[] json_val = json_val_buf[0 .. json_len];

                    Array!char expanded;
                    ushort bk = rs.body_key_offset;
                    ushort bv = rs.body_val_offset;
                    if (bk < ushort.max && bv < ushort.max)
                        expanded.append(body_tmpl[0 .. bk], '"', key, '"', body_tmpl[bk .. bv], json_val, body_tmpl[bv .. $]);
                    else if (bk < ushort.max)
                        expanded.append(body_tmpl[0 .. bk], '"', key, '"', body_tmpl[bk .. $]);
                    else
                        expanded.append(body_tmpl[0 .. bv], json_val, body_tmpl[bv .. $]);

                    Variant expansion = parse_json(expanded[]);
                    if (!expansion.isNull)
                    {
                        if (merged_body.isNull)
                            merged_body = expansion;
                        else
                            deep_merge(merged_body, expansion);
                    }
                }
            }

            first = false;
        }

        if (rs.path_val_offset < ushort.max)
            merged_path ~= path_tmpl[rs.path_val_offset .. $];
        else if (rs.path_key_offset < ushort.max)
            merged_path ~= path_tmpl[rs.path_key_offset .. $];

        const(char)[] path = path_tmpl[];
        if (!merged_path.empty)
            path = merged_path[];

        const(char)[] body;
        Array!char body_buf;
        if (req.format_type == HTTPRequestDesc.FormatType.form)
        {
            if (rs.body_val_offset < ushort.max)
                form_buf ~= body_tmpl[rs.body_val_offset .. $];
            else if (rs.body_key_offset < ushort.max)
                form_buf ~= body_tmpl[rs.body_key_offset .. $];
            body = form_buf[];
        }
        else if (req.format_type == HTTPRequestDesc.FormatType.json)
        {
            if (!merged_body.isNull)
            {
                ptrdiff_t len = write_json(merged_body, null, true);
                if (len > 0)
                {
                    body_buf.resize(len);
                    write_json(merged_body, body_buf[], true);
                    body = body_buf[];
                }
            }
        }

        if (submit_request(rs.request_index, req.method, path, body, req.format_type))
        {
            rs.in_flight = true;
            rs.last_request = now;
        }
    }

    bool submit_request(ushort req_idx, HTTPMethod method, const(char)[] path, const(char)[] body = null, HTTPRequestDesc.FormatType fmt = HTTPRequestDesc.FormatType.none)
    {
        if (_in_flight_count >= _in_flight_queue.length)
            return false;

        HTTPParam[1] ct_header;
        if (body.length > 0)
        {
            if (fmt == HTTPRequestDesc.FormatType.json)
                ct_header[0] = HTTPParam(StringLit!"Content-Type", StringLit!"application/json");
            else if (fmt == HTTPRequestDesc.FormatType.form)
                ct_header[0] = HTTPParam(StringLit!"Content-Type", StringLit!"application/x-www-form-urlencoded");
            else
                ct_header[0] = HTTPParam(StringLit!"Content-Type", StringLit!"text/plain");
        }

        version (DebugHTTPClientBinding)
        {
            import urt.meta.enuminfo;
            log.debug_("HTTP request: ", enum_key_from_value!HTTPMethod(method), " ", path,
                body.length > 0 ? " [body: " : "", body.length > 0 ? body : "", body.length > 0 ? "]" : "");
        }

        _client.request(method, path, &on_response, cast(const(void)[])body, null, body.length > 0 ? ct_header[] : null);

        ubyte tail = cast(ubyte)((_in_flight_head + _in_flight_count) % _in_flight_queue.length);
        _in_flight_queue[tail] = req_idx;
        ++_in_flight_count;
        return true;
    }

    static bool element_is_due(ref const HTTPSampleElement se, MonoTime now)
    {
        if (se.sampled && se.sample_time_ms == 0)
            return false; // constant, already sampled
        if (se.sample_time_ms == ushort.max)
            return false; // on-demand only
        if (se.sampled)
        {
            long elapsed = (now - se.last_sample).as!"msecs";
            if (elapsed < se.sample_time_ms)
                return false;
        }
        return true;
    }

    const(char)[] format_element_value(ref const HTTPSampleElement se)
    {
        const Variant v = se.element.value;
        const(DataFormat)* fmt = se.desc.fmt;
        if (fmt.is_text)
            return v.isString ? v.asString : null;
        if (!fmt.is_scalar)
            return null;

        Scalar scalar;
        if (!unbox_scalar(v, *fmt, scalar))
            return null;
        char[] buffer = cast(char[])talloc(256);
        ptrdiff_t length = format_record(scalar.raw[0 .. fmt.stride], se.desc, buffer);
        return length >= 0 ? buffer[0 .. length] : null;
    }

    int on_response(ref const HTTPMessage response)
    {
        if (_in_flight_count == 0)
            return 0;

        // Guard against re-triggering write requests when the response handler
        // writes the freshly-parsed value back into our subscribed elements.
        _self_write = true;
        scope(exit) _self_write = false;

        ushort req_idx = _in_flight_queue[_in_flight_head];
        _in_flight_head = cast(ubyte)((_in_flight_head + 1) % _in_flight_queue.length);
        --_in_flight_count;

        version (DebugHTTPClientBinding)
            log.debug_("HTTP response: status ", response.status_code, " (", response.content.length, " bytes)");

        RequestState* rs;
        foreach (ref req; _request_states[])
        {
            if (req.request_index == req_idx)
            {
                req.in_flight = false;
                rs = &req;
                break;
            }
        }

        // handle redirects
        if (response.status_code >= 300 && response.status_code < 400)
        {
            const(char)[] location;
            foreach (ref h; response.headers[])
            {
                if (h.key[].ieq("location"))
                {
                    location = h.value[];
                    break;
                }
            }

            if (location.empty)
            {
                log.warning("redirect with no Location header");
            }
            else if (location[0] == '/')
            {
                // Relative path - same host, URI update
                // TODO: cache redirect and retry with new path
                log.warning("URI redirect to '", location, "' - not yet implemented");
            }
            else
            {
                // Absolute URL - need to compare scheme and host against
                // client's current connection to classify as:
                //   1. protocol upgrade/downgrade (scheme differs)
                //   2. cross-host redirect (host differs)
                //   3. URI update (same scheme+host, different path)
                // TODO: parse Location URL, compare to client, handle case 3
                log.warning("redirect to '", location, "' - not yet implemented");
            }
            report_poll(false);
            return 0;
        }

        if (response.status_code < 200 || response.status_code >= 300)
        {
            log.warning("request returned status ", response.status_code);
            report_poll(false);
            return 0;
        }

        if (response.content.length == 0 || rs is null)
        {
            report_poll(true);
            return 0;
        }

        ref const HTTPRequestDesc req = get_http_request(*_profile_data, req_idx);

        if (req.parse_mode == HTTPRequestDesc.ParseMode.none)
        {
            report_poll(true);
            return 0;
        }

        if (req.parse_mode == HTTPRequestDesc.ParseMode.regex)
        {
            bool matched;
            foreach (ref se; _elements[])
            {
                ref const HTTPElementDesc http = _profile_data.get_section!HTTPElementDesc(http_section_kind, se.http_index);
                if (http.request_index != req_idx)
                    continue;

                const(char)[] pattern = http.get_identifier(*_profile_data);
                if (pattern.empty)
                    continue;

                import urt.string.regex;
                RegexMatch rmatch;
                if (!regex_match(cast(char[])response.content[], pattern, rmatch))
                    continue;

                const(char)[] capture = rmatch.num_captures > 0 ? rmatch.captures[0] : rmatch.full;
                if (apply_text_value(se.element, capture, se.desc, response.timestamp))
                {
                    se.last_sample = getTime();
                    se.sampled = true;
                    matched = true;
                }
            }
            report_poll(matched);
            return 0;
        }

        Variant json = parse_json(cast(const(char)[])response.content[]);
        if (json.isNull)
        {
            log.warning("response is not a JSON document");
            report_poll(false);
            return 0;
        }

        if (rs.success_expr)
        {
            if (!evaluate_success(json, rs.success_expr))
            {
                log.warning("success check failed for request");
                report_poll(false);
                return 0;
            }
        }

        Variant* data = &json;
        const(char)[] root_path = rs.resolved_root_path ? rs.resolved_root_path[] : req.get_root_path(*_profile_data);
        if (!root_path.empty)
        {
            data = walk_json_path(json, root_path);
            if (data is null)
            {
                log.warning("root path '", root_path, "' not found in response");
                report_poll(false);
                return 0;
            }
        }

        bool sampled;
        const(char)[] parse_tmpl = rs.resolved_parse_template ? rs.resolved_parse_template[] : req.get_parse_template(*_profile_data);

        foreach (ref se; _elements[])
        {
            ref const HTTPElementDesc http = _profile_data.get_section!HTTPElementDesc(http_section_kind, se.http_index);
            if (http.request_index != req_idx)
                continue;

            const(char)[] identifier = http.get_identifier(*_profile_data);
            if (identifier.empty)
                continue;

            const(char)[] resp_path = http.get_response_path(*_profile_data);
            if (!resp_path.empty)
                identifier = resp_path;

            Variant* val;

            if (!parse_tmpl.empty)
                val = resolve_parse_template(*data, parse_tmpl, identifier, http.identifier_quoted);
            else if (http.identifier_quoted)
            {
                if (data.isObject)
                    val = data.getMember(identifier);
            }
            else
                val = walk_json_path(*data, identifier);

            if (val is null)
                continue;

            if (!apply_value(se.element, *val, se.desc, response.timestamp))
                continue;
            se.last_sample = getTime();
            se.sampled = true;
            sampled = true;

            version (DebugHTTPClientBinding)
                log.trace("HTTP sampled: ", se.element.id, " = ", se.element.value);
        }

        report_poll(sampled);
        return 0;
    }

    Variant* resolve_parse_template(ref Variant data, const(char)[] tmpl, const(char)[] key, bool key_quoted)
    {
        size_t key_start = tmpl.findFirst("{key}");
        if (key_start >= tmpl.length)
            return walk_json_path(data, tmpl);

        const(char)[] prefix = tmpl[0 .. key_start];
        const(char)[] suffix = tmpl[key_start + 5 .. $];

        Variant* current = &data;
        if (!prefix.empty)
        {
            if (prefix[$ - 1] == '.')
                prefix = prefix[0 .. $ - 1];
            if (!prefix.empty)
            {
                current = walk_json_path(*current, prefix);
                if (current is null)
                    return null;
            }
        }

        // Quoted = flat member lookup; unquoted = dot-walk
        if (key_quoted)
        {
            if (!current.isObject)
                return null;
            current = current.getMember(key);
        }
        else
            current = walk_json_path(*current, key);
        if (current is null)
            return null;

        if (!suffix.empty)
        {
            if (suffix[0] == '.')
                suffix = suffix[1 .. $];
            if (!suffix.empty)
            {
                current = walk_json_path(*current, suffix);
                if (current is null)
                    return null;
            }
        }

        return current;
    }

}

bool evaluate_success(ref Variant json, Expression* expr)
{
    import urt.map : Map;

    if (!expr)
        return true;

    Map!(String, Variant) locals;
    if (json.isObject)
    {
        foreach (key, ref val; json)
            locals[make_string(key)] = val;
    }

    EvalContext ctx;
    ctx.locals = &locals;
    Variant result = expr.evaluate(ctx);
    if (!result.isBool)
        return false; // a success expression that yields a non-bool is a profile error; treat as failure
    return result.asBool;
}

Variant* walk_json_path(ref Variant root, const(char)[] path)
{
    Variant* current = &root;

    while (!path.empty)
    {
        if (current.isNull)
            return null;

        const(char)[] segment;
        size_t dot = path.findFirst('.');
        if (dot < path.length)
        {
            segment = path[0 .. dot];
            path = path[dot + 1 .. $];
        }
        else
        {
            segment = path;
            path = null;
        }
        if (segment.empty)
            continue;

        // check for array index: "name[0]"
        size_t bracket = segment.findFirst('[');
        if (bracket < segment.length)
        {
            const(char)[] name = segment[0 .. bracket];
            const(char)[] idx_str = segment[bracket + 1 .. $];

            if (!name.empty)
            {
                if (!current.isObject)
                    return null;
                current = current.getMember(name);
                if (current is null)
                    return null;
            }

            size_t close = idx_str.findFirst(']');
            if (close < idx_str.length)
                idx_str = idx_str[0 .. close];

            size_t taken;
            ulong idx = parse_uint_with_base(idx_str, &taken);
            if (taken == 0 || !current.isArray)
                return null;
            if (idx >= current.length)
                return null;

            current = &(*current)[cast(size_t)idx];
        }
        else
        {
            if (!current.isObject)
                return null;
            current = current.getMember(segment);
            if (current is null)
                return null;
        }
    }

    return current;
}

// merge `source` into `target`:
// - Object keys: recurse
// - Arrays: append source elements to target
// - Scalars: source overwrites target
void deep_merge(ref Variant target, ref Variant source)
{
    if (target.isObject && source.isObject)
    {
        foreach (key, ref val; source)
        {
            Variant* existing = target.getMember(key);
            if (existing !is null)
                deep_merge(*existing, val);
            else
                target[key] = val;
        }
    }
    else if (target.isArray && source.isArray)
    {
        ref arr = target.asArray();
        foreach (ref v; source.asArray()[])
            arr ~= v;
    }
    else
        target = source;
}

bool apply_text_value(Element* element, const(char)[] token, ref const SampleDesc desc, SysTime timestamp)
{
    const(DataFormat)* fmt = desc.fmt;
    if (fmt.is_text)
    {
        if (element.format == desc.format)
            element.write_sample(token, timestamp);
        else
            element.value(token, timestamp);
        return true;
    }

    ubyte[64] record = void;
    if (fmt.stride > record.length || !parse_record(token, desc, record[0 .. fmt.stride]))
        return false;
    if (element.format == desc.format)
        element.write_record(record[0 .. fmt.stride], timestamp);
    else
        element.value(box_record(record.ptr, *fmt), timestamp);
    return true;
}

bool apply_value(Element* element, ref const Variant val, ref const SampleDesc desc, SysTime timestamp)
{
    if (val.isNull)
    {
        // clear the element value; is this the correct thing to do?
        element.value(Variant(), timestamp);
        return true;
    }

    if (val.isString)
        return apply_text_value(element, val.asString(), desc, timestamp);

    const(DataFormat)* fmt = desc.fmt;
    char[128] token_buffer = void;
    const(char)[] token;
    if (val.isBool && fmt.type != ValueType.bool_)
        token = val.asBool ? "1" : "0";
    else
    {
        ptrdiff_t length = write_json(val, token_buffer[], true);
        if (length <= 0)
            return false;
        token = token_buffer[0 .. length];
    }
    return apply_text_value(element, token, desc, timestamp);
}


private:

HTTPRequestDesc[] mutable_requests(void[] root) pure
{
    size_t count = (root.length - ushort.sizeof) / HTTPRequestDesc.sizeof;
    return (cast(HTTPRequestDesc*)(cast(ubyte*)root.ptr + ushort.sizeof))[0 .. count];
}

ushort find_request_index(ref const Profile profile, const(char)[] name)
{
    if (name.empty)
        return ushort.max;
    foreach (i, ref request; get_http_requests(profile))
        if (request.get_name(profile) == name)
            return cast(ushort)i;
    return ushort.max;
}


unittest
{
    import urt.format.json : parse_json;
    import urt.meta.enuminfo : enum_info, VoidEnumInfo;
    import urt.si.unit : Ampere, ScaledUnit;
    import manager.sample.spec : compile_spec, stream_le_context;

    // walk_json_path

    Variant json = parse_json(`{"a": {"b": {"c": 42}}, "arr": [10, 20, 30], "x": 1}`);

    // simple dotted path
    assert(*walk_json_path(json, "a.b.c") == 42);

    // single key
    assert(*walk_json_path(json, "x") == 1);

    // array indexing
    assert(*walk_json_path(json, "arr[0]") == 10);
    assert(*walk_json_path(json, "arr[2]") == 30);

    // array out of bounds
    assert(walk_json_path(json, "arr[5]") is null);

    // missing key
    assert(walk_json_path(json, "a.missing") is null);
    assert(walk_json_path(json, "nonexistent") is null);

    // nested path through object then array
    Variant json2 = parse_json(`{"data": {"items": [{"id": 1}, {"id": 2}]}}`);
    assert(*walk_json_path(json2, "data.items[1].id") == 2);

    // empty path returns root
    assert(walk_json_path(json, "") !is null);

    // deep_merge

    // object merge: non-overlapping keys
    Variant a = parse_json(`{"x": 1}`);
    Variant b = parse_json(`{"y": 2}`);
    deep_merge(a, b);
    assert(*a.getMember("x") == 1);
    assert(*a.getMember("y") == 2);

    // object merge: overlapping scalar - source wins
    Variant c = parse_json(`{"x": 1}`);
    Variant d = parse_json(`{"x": 99}`);
    deep_merge(c, d);
    assert(*c.getMember("x") == 99);

    // object merge: nested recursion
    Variant e = parse_json(`{"a": {"x": 1, "y": 2}}`);
    Variant f = parse_json(`{"a": {"y": 99, "z": 3}}`);
    deep_merge(e, f);
    Variant* ea = e.getMember("a");
    assert(*ea.getMember("x") == 1);
    assert(*ea.getMember("y") == 99);
    assert(*ea.getMember("z") == 3);

    // scalar overwrite
    Variant g = parse_json(`"hello"`);
    Variant h = parse_json(`42`);
    deep_merge(g, h);
    assert(g == 42);

    // array append - the API use case: {"paths": ["a"]} + {"paths": ["b"]} -> {"paths": ["a", "b"]}
    Variant p1 = parse_json(`{"paths": ["inv.battery.voltage"]}`);
    Variant p2 = parse_json(`{"paths": ["inv.battery.current"]}`);
    deep_merge(p1, p2);
    Variant* paths = p1.getMember("paths");
    assert(paths !is null);
    assert(paths.isArray);
    assert(paths.length == 2);
    assert((*paths)[0] == Variant("inv.battery.voltage"));
    assert((*paths)[1] == Variant("inv.battery.current"));

    // JSON tokens use the same typed descriptor path in both directions.
    SampleDesc amps;
    assert(compile_spec("f64:100mA", stream_le_context, ScaledUnit(), 1, null, null, amps));
    Element current;
    current.format = amps.format;
    assert(!current.has_value && current.record_update == SysTime());
    SysTime first = getSysTime();
    Variant raw_current = parse_json("0");
    assert(apply_value(&current, raw_current, amps, first));
    assert(current.has_value && current.record_update == first && current.normalised_value == 0);
    raw_current = Variant(123);
    assert(apply_value(&current, raw_current, amps, first + msecs(1)));
    double current_amps = current.scaled_value(ScaledUnit(Ampere));
    assert(current_amps > 12.299 && current_amps < 12.301);

    Scalar current_record;
    assert(unbox_scalar(current.value, *amps.fmt, current_record));
    char[32] current_text = void;
    ptrdiff_t current_length = format_record(current_record.raw[0 .. amps.fmt.stride], amps, current_text[]);
    assert(current_length > 0);
    Scalar current_round_trip;
    assert(parse_record(current_text[0 .. current_length], amps, current_round_trip.raw[0 .. amps.fmt.stride]));
    assert(current_round_trip.raw == current_record.raw);

    enum TestMode : ubyte { off, on, automatic }
    const(VoidEnumInfo)* mode_info = enum_info!TestMode.make_void();
    const(VoidEnumInfo)* resolve_mode(const(char)[] name) nothrow @nogc
        => name == "TestMode" ? mode_info : null;
    SampleDesc mode_desc;
    assert(compile_spec("enum8:TestMode", stream_le_context, ScaledUnit(), 1, null, &resolve_mode, mode_desc));
    Element mode;
    mode.format = mode_desc.format;
    Variant raw_mode = Variant(2);
    assert(apply_value(&mode, raw_mode, mode_desc, getSysTime()));
    assert(mode.value.is_enum && mode.value.asLong == 2);

    SampleDesc text_desc;
    assert(compile_spec("str", stream_le_context, ScaledUnit(), 1, null, null, text_desc));
    Element text;
    text.format = text_desc.format;
    Variant raw_text = Variant("native");
    assert(apply_value(&text, raw_text, text_desc, getSysTime()));
    assert(text.value == "native");

    // evaluate_success

    Variant ok_json = parse_json(`{"result": "OK", "count": 5}`);
    Variant fail_json = parse_json(`{"result": "FAIL", "count": 0}`);

    // null expression - defaults to true
    assert(evaluate_success(ok_json, null));

    // string equality via $var
    const(char)[] program = `$result == "OK"`;
    auto expr1 = parse_expression(program);
    assert(evaluate_success(ok_json, expr1));
    assert(!evaluate_success(fail_json, expr1));

    // numeric comparison
    program = "$count > 0";
    auto expr2 = parse_expression(program);
    assert(evaluate_success(ok_json, expr2));
    assert(!evaluate_success(fail_json, expr2));
    program = "$count == 5";
    auto expr3 = parse_expression(program);
    assert(evaluate_success(ok_json, expr3));
    assert(!evaluate_success(fail_json, expr3));

    // non-object JSON - locals empty
    Variant scalar = parse_json(`42`);
    assert(evaluate_success(scalar, null));
}

unittest
{
    import manager.sample : desc_by_index, parse_record;
    import manager.series : box_record, Scalar, ValueType;
    import urt.si.quantity : VarQuantity;
    import urt.si.unit : Ampere, ScaledUnit;

    HTTPBindingModule* module_ = alloc!HTTPBindingModule();
    http_section_kind = register_profile_section("http", module_);
    http_requests_kind = register_profile_root_section("requests", module_);

    static immutable string conf =
        "enum: Mode\n" ~
        "\toff: 0\n" ~
        "\teco: 1\n" ~
        "elements:\n" ~
        "\thttp: status, current, f64:100mA\tdesc: current\n" ~
        "\thttp: status, mode, enum8:Mode\tdesc: mode\n" ~
        "\thttp: status, label, str\tdesc: label\n" ~
        "\thttp: , target, u16, W\tdesc: target\n" ~
        "\t\twrite: update, requested\n" ~
        "requests:\n" ~
        "\trequest: status, GET, /status\n" ~
        "\trequest: update, POST, /update\n" ~
        "\t\tformat: json, payload\n" ~
        "device-template:\n" ~
        "\tcomponent:\n" ~
        "\t\tid: settings\n" ~
        "\t\telement-map: target, @target\n";

    Profile* profile = parse_profile(conf, "http-test");
    assert(profile !is null);
    assert(profile.find_element("current") == 0);
    assert(profile.find_element("mode") == 1);
    assert(profile.find_element("label") == 2);
    assert(profile.find_element("target") == 3);

    const(HTTPRequestDesc)[] requests = get_http_requests(*profile);
    assert(requests.length == 2);
    assert(requests[0].method == HTTPMethod.GET && requests[0].get_path(*profile) == "/status");
    assert(requests[1].format_type == HTTPRequestDesc.FormatType.json);
    assert(requests[1].get_body_template(*profile) == "payload");

    ref const HTTPElementDesc current = profile.get_section!HTTPElementDesc(http_section_kind, 0);
    assert(current.request_index == 0);
    auto current_desc = desc_by_index(current.desc);
    assert(current_desc.fmt.type == ValueType.f64);
    Scalar scalar;
    assert(parse_record("1", current_desc, scalar.raw[0 .. current_desc.fmt.stride]));
    VarQuantity value = box_record(scalar.raw.ptr, *current_desc.fmt).asQuantity();
    double amps = value.adjust_scale(ScaledUnit(Ampere)).value;
    assert(amps > 0.099 && amps < 0.101);

    ref const HTTPElementDesc mode = profile.get_section!HTTPElementDesc(http_section_kind, 1);
    assert(desc_by_index(mode.desc).fmt.enum_info is profile.find_enum_template("Mode"));
    ref const HTTPElementDesc label = profile.get_section!HTTPElementDesc(http_section_kind, 2);
    assert(desc_by_index(label.desc).fmt.is_text);

    ref const HTTPElementDesc target = profile.get_section!HTTPElementDesc(http_section_kind, 3);
    assert(target.request_index == ushort.max && target.write_request_index == 1);
    assert(target.get_write_key(*profile) == "requested");

    DeviceTemplate* device = profile.get_model_template(null);
    assert(device !is null);
    auto components = device.components(*profile);
    assert(!components.empty);
    auto elements = components.front().elements(*profile);
    assert(!elements.empty);
    assert(elements.front().get_element_desc(*profile).access == manager.profile.Access.write);
}
