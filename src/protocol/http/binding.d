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
    bool has_success;   // even if the expression is empty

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
            bool has_success;

            foreach (ref sub; request.sub_items)
            {
                switch (sub.name)
                {
                    case "success":
                        success_expr = sub.value;
                        has_success = true;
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
            desc.has_success = has_success;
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
    bool write_dirty; // changed, and not yet sent
    bool write_sent;  // given to the client, and not yet answered
    bool value_lost;  // its write was discarded or not confirmed, and it has not been read since

    // a poll reply may be older than the write
    bool holds_write() const pure nothrow @nogc
        => write_dirty || write_sent;
}

struct RequestState
{
    String resolved_path;
    String resolved_body_template;
    String success_text;        // the expression refers to its characters
    Expression* success_expr;
    String resolved_root_path;
    String resolved_parse_template;
    ushort request_index;
    ushort min_sample_ms;
    MonoTime last_request;
    HTTPMessage* request; // in flight
    bool is_read;     // an element takes its value from the response
    bool refresh;     // a write needs a value from this request, due or not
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
    bool has_values() const => sub_offsets[2] < ushort.max || sub_offsets[3] < ushort.max;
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
        if (_client.get is value)
            return;
        if (_subscribed)
        {
            _client.unsubscribe(&state_change);
            _subscribed = false;
        }
        clear_elements(); // while the old client can cancel their requests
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
        clear_elements(); // before super.shutdown releases the profile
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
        e.value_lost = _lost_values[].contains(element);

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
            build_request_state(http_desc.request_index, e.sample_time_ms, can_read(http_desc), param_names, param_values);
        if (http_desc.write_request_index != ushort.max)
        {
            build_request_state(http_desc.write_request_index, ushort.max, false, param_names, param_values);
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

            if (!running)
            {
                log.warning("discarded a write to '", se.element.id, "' while offline");
                se.value_lost = can_read(http);
                return;
            }
            se.value_lost = false;

            foreach (ref rs; _request_states[])
            {
                if (rs.request_index == http.write_request_index)
                {
                    se.write_dirty = true;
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
            if (rs.request)
                continue;

            if (!rs.write_dirty && !rs.refresh)
            {
                if (rs.min_sample_ms == ushort.max)
                {
                    if (!rs.has_constant || rs.last_request != MonoTime.init)
                        continue;
                }
                else
                {
                    long elapsed_ms = (now - rs.last_request).as!"msecs";
                    if (elapsed_ms < rs.min_sample_ms && rs.last_request != MonoTime.init)
                        continue;
                }
            }

            if (!send_request(rs, now, rs.write_dirty))
                return; // a failed send may have taken the client down, and the requests with it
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
    Array!(Element*) _lost_values; // across a restart

    void state_change(ActiveObject obj, StateSignal signal)
    {
        if (signal == StateSignal.offline)
        {
            set_device_online(false);
            restart();
        }
    }

    void clear_elements()
    {
        HTTPClient c = _client.get;
        foreach (ref rs; _request_states[])
        {
            if (rs.request && c && c.cancel(rs.request))
                rs.request = null;
        }
        if (_profile_data && !_elements.empty)
        {
            _lost_values.clear();
            foreach (ref se; _elements[])
            {
                ref const HTTPElementDesc http = _profile_data.get_section!HTTPElementDesc(http_section_kind, se.http_index);
                if (http.write_request_index != ushort.max)
                    se.element.unsubscribe(&on_element_change);
                if (se.write_sent)
                {
                    if (find_request_state(http.write_request_index).request)
                        log.warning("write to '", se.element.id, "' was not confirmed");
                    else
                        log.warning("discarded an unsent write to '", se.element.id, "'");
                }
                if (se.write_dirty)
                    log.warning("discarded an unsent write to '", se.element.id, "'");
                if (se.value_lost || (se.holds_write && can_read(http)))
                    _lost_values ~= se.element;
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
    }

    // TODO: DELETE THIS QUEUE THING; IT'S A HACK, HTTPClient NEEDS TO RETURN A HANDLE
    ushort[16] _in_flight_queue;
    ubyte _in_flight_head;
    ubyte _in_flight_count;

    void build_request_state(ushort req_idx, ushort sample_ms, bool is_read, const(char)[][] param_names, const(char)[][] param_values)
    {
        ref const HTTPRequestDesc req = get_http_request(*_profile_data, req_idx);
        if (req.parse_mode == HTTPRequestDesc.ParseMode.none)
            is_read = false;

        foreach (ref rs; _request_states)
        {
            if (rs.request_index == req_idx)
            {
                rs.is_read |= is_read;
                if (sample_ms > 0 && sample_ms < rs.min_sample_ms)
                    rs.min_sample_ms = sample_ms;
                else if (sample_ms == 0)
                    rs.has_constant = true;
                return;
            }
        }

        RequestState* rs = &_request_states.pushBack();
        rs.request_index = req_idx;
        rs.is_read = is_read;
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

        if (missing_param !is null)
            log.warning(name, ": HTTP request '", req.get_name(*_profile_data), "' ", missing_use,
                " uses profile parameter '", missing_param, "', but it is not set");
        else if (unclosed_token)
            log.warning("un-closed placeholder token in request '", req.get_name(*_profile_data), '\'');
        else if (has_singular && has_plural)
            log.warning("request '", req.get_name(*_profile_data), "' mixes singular and plural placeholders");
        else if (req.has_success && req.parse_mode != HTTPRequestDesc.ParseMode.json)
            log.warning("request '", req.get_name(*_profile_data), "' has a success expression, which needs a JSON response");
        else if (req.has_success && !parse_success(*rs, String(success_expr.move)))
            log.warning("request '", req.get_name(*_profile_data), "' cannot use its success expression '", rs.success_text, "'");
        else
        {
            rs.is_batch = has_plural;
            rs.has_substitutions = has_singular || has_plural;
            return;
        }
        _request_states.popBack();
    }

    static bool parse_success(ref RequestState rs, String text)
    {
        rs.success_text = text.move;
        const(char)[] remaining = rs.success_text[];
        rs.success_expr = parse_expression(remaining);
        if (!rs.success_expr)
            return false;
        if (remaining.trim.empty)
            return true;
        free_expression(rs.success_expr);
        return false;
    }

    // false if the client would not take the request
    bool send_request(ref RequestState rs, MonoTime now, bool is_write)
    {
        if (rs.has_substitutions && !rs.is_batch)
        {
            // per-element request
            foreach (i, ref se; _elements[])
            {
                ref const HTTPElementDesc http = _profile_data.get_section!HTTPElementDesc(http_section_kind, se.http_index);
                ushort match_idx = is_write ? http.write_request_index : http.request_index;
                if (match_idx != rs.request_index)
                    continue;
                if (is_write ? !se.write_dirty : !element_is_due(se, now))
                    continue;

                // NOTE: just one per frame to mitigate flooding?
                // TODO: probably a bad strategy, the client should queue or dispatch many at once...?
                return send_batch(rs, now, is_write, (&se)[0..1]);
            }
            if (is_write)
                rs.write_dirty = false;
            return true;
        }

        if (is_write && rs.is_batch && !batch_is_ready(rs))
            return true;
        if (!send_batch(rs, now, is_write, _elements[]))
            return false;
        if (is_write)
            rs.write_dirty = false;
        return true;
    }

    // A write-only value has no source but ours, so a batch carries it whatever became of its last write.
    bool can_read(ref const HTTPElementDesc http) const
        => http.request_index != ushort.max && !http.get_identifier(*_profile_data).empty;

    // A batch also carries the values that did not change, and a lost one must not go out with them. It is
    // read again first, or the batch is discarded if that cannot be done. A request that carries values is
    // not a safe way to read, as it may write them.
    bool batch_is_ready(ref RequestState rs)
    {
        if (!rs.has_values)
            return true;
        foreach (ref se; _elements[])
        {
            ref const HTTPElementDesc http = _profile_data.get_section!HTTPElementDesc(http_section_kind, se.http_index);
            if (http.write_request_index != rs.request_index || !se.value_lost)
                continue;
            RequestState* read = find_request_state(http.request_index);
            if (read && !read.has_values && (read.is_batch || !read.has_substitutions))
                read.refresh = !read.request;
            else
                discard_batch(rs, se.element);
            return false;
        }
        return true;
    }

    void discard_batch(ref RequestState rs, const(Element)* missing)
    {
        rs.write_dirty = false;
        foreach (ref se; _elements[])
        {
            ref const HTTPElementDesc http = _profile_data.get_section!HTTPElementDesc(http_section_kind, se.http_index);
            if (!se.write_dirty || http.write_request_index != rs.request_index)
                continue;
            log.warning("discarded an unsent write to '", se.element.id, "': the value of '", missing.id, "' is not known");
            se.write_dirty = false;
            se.value_lost = can_read(http);
        }
    }

    RequestState* find_request_state(ushort req_idx)
    {
        foreach (ref rs; _request_states[])
        {
            if (rs.request_index == req_idx)
                return &rs;
        }
        return null;
    }

    bool send_batch(ref RequestState rs, MonoTime now, bool is_write, HTTPSampleElement[] elements)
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

        HTTPMessage* request = submit_request(rs.request_index, req.method, path, body, req.format_type);
        if (!request)
            return false; // which may have cleared the request states

        rs.request = request;
        rs.refresh = false;
        rs.last_request = now;
        if (is_write)
        {
            foreach (ref se; elements)
            {
                if (se.write_dirty && _profile_data.get_section!HTTPElementDesc(http_section_kind, se.http_index).write_request_index == rs.request_index)
                {
                    se.write_dirty = false;
                    se.write_sent = true;
                }
            }
        }
        return true;
    }

    HTTPMessage* submit_request(ushort req_idx, HTTPMethod method, const(char)[] path, const(char)[] body = null, HTTPRequestDesc.FormatType fmt = HTTPRequestDesc.FormatType.none)
    {
        if (_in_flight_count >= _in_flight_queue.length)
            return null;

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

        HTTPMessage* request = _client.request(method, path, &on_response, cast(const(void)[])body, null, body.length > 0 ? ct_header[] : null);
        if (!request)
            return null;

        ubyte tail = cast(ubyte)((_in_flight_head + _in_flight_count) % _in_flight_queue.length);
        _in_flight_queue[tail] = req_idx;
        ++_in_flight_count;
        return request;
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

        RequestState* rs = find_request_state(req_idx);
        if (rs)
            rs.request = null;

        scope(exit)
        {
            // a write that waited for a value cannot be sent if this did not supply it
            foreach (ref se; _elements[])
            {
                ref const HTTPElementDesc http = _profile_data.get_section!HTTPElementDesc(http_section_kind, se.http_index);
                if (!se.value_lost || http.request_index != req_idx)
                    continue;
                RequestState* write = find_request_state(http.write_request_index);
                if (write && write.is_batch && write.write_dirty)
                    discard_batch(*write, se.element);
            }
        }

        foreach (ref se; _elements[])
        {
            if (_profile_data.get_section!HTTPElementDesc(http_section_kind, se.http_index).write_request_index == req_idx)
                se.write_sent = false;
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

        if (rs is null || (!rs.is_read && !rs.success_expr))
        {
            report_poll(true);
            return 0;
        }

        if (response.content.length == 0)
        {
            log.warning("response is empty");
            report_poll(false);
            return 0;
        }

        ref const HTTPRequestDesc req = get_http_request(*_profile_data, req_idx);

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
                if (apply_text_value(se.element, capture, se.desc, response.timestamp, se.holds_write))
                {
                    se.last_sample = getTime();
                    se.sampled = true;
                    se.value_lost = false;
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
        if (!rs.is_read)
        {
            report_poll(true);
            return 0;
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

            if (!apply_value(se.element, *val, se.desc, response.timestamp, se.holds_write))
                continue;
            se.last_sample = getTime();
            se.sampled = true;
            se.value_lost = false;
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

    version (unittest)
    {
    public:
        enum http_write_profile =
            "elements:\n" ~
            "\thttp: status, a, u16\tdesc: a, , high\n" ~
            "\t\twrite: set, a\n" ~
            "\thttp: status, b, u16\tdesc: b, , ondemand\n" ~
            "\t\twrite: set, b\n" ~
            "\thttp: status, c, u16\tdesc: c, , high\n" ~
            "\t\twrite: feed, c\n" ~
            "\thttp: status, d, u16\tdesc: d, , high\n" ~
            "\t\twrite: feed, d\n" ~
            "\thttp: page, \"e=([0-9]+)\", u16\tdesc: e, , high\n" ~
            "\t\twrite: set, e\n" ~
            "\thttp: , m, u16\tdesc: m\n" ~
            "\t\twrite: meter, m\n" ~
            "\thttp: , n, u16\tdesc: n\n" ~
            "\t\twrite: meter, n\n" ~
            "\thttp: status, p, u16\tdesc: p, , high\n" ~
            "\t\twrite: meter, p\n" ~
            "\thttp: sync, s, u16\tdesc: s, , ondemand\n" ~
            "\t\twrite: sync, s\n" ~
            "\thttp: sync, t, u16\tdesc: t, , ondemand\n" ~
            "\t\twrite: sync, t\n" ~
            "\thttp: , v, u16\tdesc: v\n" ~
            "\t\twrite: sync, v\n" ~
            "requests:\n" ~
            "\trequest: status, GET, /status\n" ~
            "\trequest: page, GET, /page\n" ~
            "\t\tparse: regex\n" ~
            "\trequest: set, POST, \"/set?{key}={value}\"\n" ~
            "\trequest: feed, POST, \"/feed?{keys}={values}\"\n" ~
            "\trequest: meter, POST, \"/meter?{keys}={values}\"\n" ~
            "\trequest: sync, POST, \"/sync?{keys}={values}\"\n" ~
            "device-template:\n" ~
            "\tcomponent:\n" ~
            "\t\tid: x\n" ~
            "\t\telement-map: a, @a\n" ~
            "\t\telement-map: b, @b\n" ~
            "\t\telement-map: c, @c\n" ~
            "\t\telement-map: d, @d\n" ~
            "\t\telement-map: e, @e\n" ~
            "\t\telement-map: m, @m\n" ~
            "\t\telement-map: n, @n\n" ~
            "\t\telement-map: s, @s\n" ~
            "\t\telement-map: t, @t\n" ~
            "\t\telement-map: v, @v\n" ~
            "\t\telement-map: p, @p\n";

        // needs the profile above to be loaded as http-write-test
        static void test_http_writes()
        {
            import router.stream : Stream;

            static class TestStream : Stream
            {
            nothrow @nogc:

                ~this() {}
                enum type_name = "http-write-test-stream";
                Array!char sent;
                bool refuse;
                this(CID id, ObjectFlags flags = ObjectFlags.none) { super(collection_type_info!TestStream, id, flags); }
                void activate() { set_state(State.running); }
                void push(const(char)[] text) { incoming(text, getTime()); }
                override size_t tx_request() const
                    => refuse ? 0 : super.tx_request();
                override ptrdiff_t transmit(const(void)[] data)
                {
                    sent ~= cast(const(char)[])data;
                    return data.length;
                }
            }

            static struct Log
            {
            nothrow @nogc:
                Array!char text;
                static void put(void* context, scope ref const LogMessage message)
                {
                    (cast(Log*)context).text ~= message.message;
                    (cast(Log*)context).text ~= '\n';
                }
                bool has(const(char)[] line)
                {
                    bool found = text[].findFirst(line) < text.length;
                    text.clear();
                    return found;
                }
            }

            Log warnings;
            LogSinkHandle sink = register_log_sink(&Log.put, &warnings, LogFilter(Severity.warning));
            scope(exit) unregister_log_sink(sink);

            TestStream wire = Collection!TestStream().alloc("http-write-wire");
            Collection!TestStream().add(wire);
            wire.activate();
            HTTPClient client = Collection!HTTPClient().alloc("http-write-client");
            Collection!HTTPClient().add(client);
            client.stream(wire);
            HTTPClientBinding binding = Collection!HTTPClientBinding().alloc("http-write-test");
            Collection!HTTPClientBinding().add(binding);
            binding.client = client;
            binding.profile = StringLit!"http-write-test";
            binding.device = StringLit!"http-write-test";

            enum status = `{"a": 1, "b": 2, "c": 3, "d": 4}`;

            // the request line sent by this update, if any
            const(char)[] sent()
            {
                wire.sent.clear();
                Collection!ProtocolBinding().update_all();
                const(char)[] text = wire.sent[];
                return text[0 .. text.findFirst(" HTTP/")];
            }
            // the request line sent on this reply, if any
            const(char)[] reply(const(char)[] body, uint status = 200)
            {
                wire.sent.clear();
                wire.push(tconcat("HTTP/1.1 ", status, " X\r\nContent-Length: ", body.length, "\r\n\r\n", body));
                const(char)[] text = wire.sent[];
                return text[0 .. text.findFirst(" HTTP/")];
            }
            void poll()
            {
                foreach (ref rs; binding._request_states[])
                    rs.last_request = MonoTime.init;
            }
            void settle()
            {
                foreach (i; 0 .. 8)
                {
                    Collection!HTTPClient().update_all();
                    sent();
                    while (binding._in_flight_count)
                        reply(binding._in_flight_queue[binding._in_flight_head] == 1 ? "e=5" : status);
                }
                warnings.text.clear();
            }

            settle();
            assert(binding.running);
            Device device = binding._bound_device;
            Element*[11] e;
            foreach (i, id; ["x.a", "x.b", "x.c", "x.d", "x.e", "x.m", "x.n", "x.s", "x.t", "x.v", "x.p"])
            {
                e[i] = device.find_element(id);
                assert(e[i] && (i >= 5 || e[i].value.asLong == i + 1));
            }

            // each changed element is sent, however lately it was polled
            e[1].value(ushort(20));
            assert(sent() == "POST /set?b=20");
            reply("{}");
            assert(sent().empty && sent().empty);
            e[1].value(ushort(21));
            e[0].value(ushort(10));
            assert(sent() == "POST /set?a=10" && sent().empty);
            reply("{}");
            assert(sent() == "POST /set?b=21");

            // a change during the request follows it, and a poll does not undo the change first
            e[1].value(ushort(22));
            poll();
            assert(sent().empty);
            assert(reply("{}") == "GET /status");
            reply(status);
            assert(e[0].value.asLong == 1 && e[1].value.asLong == 22);
            reply("e=5");
            assert(sent() == "POST /set?b=22");
            settle();

            // a reply older than the write does not undo it either
            poll();
            assert(sent() == "GET /status");
            e[2].value(ushort(30));
            assert(sent().empty);
            reply(status);
            assert(e[2].value.asLong == 30);
            assert(reply("e=5") == "POST /feed?c=30&d=4");
            reply("{}");
            e[3].value(ushort(40));
            assert(sent() == "POST /feed?c=30&d=40");

            // once the device has answered, polls apply again
            reply("", 500);
            poll();
            sent();
            reply(status);
            assert(e[2].value.asLong == 3 && e[3].value.asLong == 4);
            reply("e=5");

            // a reply without a held element's value is not contact with the device
            foreach (held; [&e[0], &e[4]])
            {
                foreach (good; [false, true])
                {
                    poll();
                    sent();
                    (*held).value(good ? ushort(51) : ushort(50));
                    binding._poll_failures = 0;
                    reply(good ? held is &e[0] ? `{"a": 1}` : status : "{}");
                    assert(binding._poll_failures == (good ? 0 : 1));
                    binding._poll_failures = 0;
                    reply(good ? "e=5" : "none");
                    assert(binding._poll_failures == (good ? 0 : 1));
                    assert((*held).value.asLong == (good ? 51 : 50));
                    settle();
                }
            }

            // a full queue keeps the write for later
            ubyte count = binding._in_flight_count;
            binding._in_flight_count = binding._in_flight_queue.length;
            e[0].value(ushort(11));
            assert(sent().empty);
            binding._in_flight_count = count;
            assert(sent() == "POST /set?a=11");

            // going offline: a write that may have arrived, one queued in the client, and one not yet given to it
            e[2].value(ushort(31));
            sent();
            e[1].value(ushort(23));
            warnings.text.clear();
            client.restart();
            assert(!binding.running && binding._elements.empty && binding._in_flight_count == 0);
            const(char)[] text = warnings.text[];
            assert(text.findFirst("write to 'a' was not confirmed") < text.length);
            assert(text.findFirst("discarded an unsent write to 'b'") < text.length);
            assert(text.findFirst("discarded an unsent write to 'c'") < text.length);

            // a write while waiting for the client is refused, and nothing is replayed when it returns
            client.disabled = true;
            foreach (i; 0 .. 4)
                assert(sent().empty);
            assert(!binding.running && !binding._elements.empty);
            foreach (known; [true, false])
            {
                warnings.text.clear();
                e[0].value(known ? ushort(12) : ushort(13));
                e[2].value(known ? ushort(32) : ushort(33));
                assert(warnings.text[].findFirst("discarded a write to 'a' while offline") < warnings.text.length);
                assert(warnings.has("discarded a write to 'c' while offline"));
                e[6].value(known ? ushort(60) : ushort(61));
                client.disabled = false;
                const(char)[] line;
                foreach (i; 0 .. 8)
                {
                    Collection!HTTPClient().update_all();
                    line = sent();
                    if (!line.empty)
                        break;
                }
                assert(line == "GET /status" && binding.running);

                // a batch waits for the value that was refused, and is discarded without it
                e[3].value(known ? ushort(41) : ushort(42));
                assert(sent().empty);
                assert(reply(known ? status : `{"a": 1}`) == "GET /page" && e[0].value.asLong == 1);
                assert(warnings.has("discarded an unsent write to 'd': the value of 'c' is not known") == !known);
                assert(reply("e=5").empty);
                assert(sent() == (known ? "POST /feed?c=3&d=41" : ""));
                if (!known)
                {
                    // the next write has it read again, due or not
                    e[3].value(ushort(43));
                    assert(sent().empty && sent() == "GET /status");
                    assert(reply(status).empty && sent() == "POST /feed?c=3&d=43");
                }
                settle();
                // nothing else can supply a value that is only written
                e[5].value(known ? ushort(50) : ushort(51));
                assert(sent() == (known ? "POST /meter?m=50&n=60&p=" : "POST /meter?m=51&n=61&p="));
                settle();
                if (known)
                {
                    client.disabled = true;
                    foreach (i; 0 .. 4)
                        sent();
                }
            }

            // a write discarded for want of another value does not hold up a later one
            e[7].value(ushort(70));
            assert(sent() == "POST /sync?s=70&t=&v=");
            reply(`{"s": 70, "t": 80}`);
            client.disabled = true;
            foreach (i; 0 .. 4)
                sent();
            e[7].value(ushort(71));
            e[10].value(ushort(71));
            client.disabled = false;
            settle();
            assert(binding.running);
            e[5].value(ushort(52));
            assert(sent().empty && sent() == "GET /status");
            assert(reply(status).empty && warnings.has("discarded an unsent write to 'm': the value of 'p' is not known"));
            e[6].value(ushort(62));
            assert(sent().empty && sent() == "GET /status");
            reply(`{"a": 1, "b": 2, "c": 3, "d": 4, "p": 9}`);
            assert(sent() == "POST /meter?m=52&n=62&p=9");
            settle();

            // a request that carries values is not used to read one back
            e[9].value(ushort(90));
            assert(sent().empty && warnings.has("discarded an unsent write to 'v': the value of 's' is not known"));
            assert(sent().empty);
            e[7].value(ushort(72));
            assert(sent() == "POST /sync?s=72&t=80&v=90");
            settle();

            // the stream refusing a write takes the client and the binding down inside the update
            warnings.text.clear();
            wire.refuse = true;
            e[0].value(ushort(13));
            assert(sent().empty);
            assert(!client.running && !binding.running && binding._in_flight_count == 0);
            assert(warnings.has("discarded an unsent write to 'a'"));
            wire.refuse = false;
            settle();
            assert(binding.running && binding._in_flight_count == 0 && e[0].value.asLong == 1);
            e[0].value(ushort(14));
            assert(sent() == "POST /set?a=14");
            reply("{}");

            // the binding alone restarts: a late response is not taken for one of its new requests
            settle();
            e[0].value(ushort(15));
            assert(sent() == "POST /set?a=15");
            warnings.text.clear();
            binding.restart();
            assert(client.running && warnings.has("write to 'a' was not confirmed"));
            foreach (i; 0 .. 4)
                assert(sent().empty);
            assert(binding.running && binding._in_flight_count == 2 && e[0].value.asLong == 15);
            assert(reply(`{"a": 7}`) == "GET /status");
            assert(binding._in_flight_count == 2 && e[0].value.asLong == 15);
            reply(status);
            assert(binding._in_flight_count == 1 && e[0].value.asLong == 1);
            settle();

            // moving to another client cancels what the old one has queued
            poll();
            assert(sent() == "GET /status");
            e[0].value(ushort(16));
            sent();
            TestStream old_wire = wire;
            HTTPClient old_client = client;
            wire = Collection!TestStream().alloc("http-write-wire-2");
            Collection!TestStream().add(wire);
            wire.activate();
            client = Collection!HTTPClient().alloc("http-write-client-2");
            Collection!HTTPClient().add(client);
            client.stream(wire);
            Collection!HTTPClient().update_all();
            warnings.text.clear();
            binding.client = client;
            assert(old_client.running && warnings.has("discarded an unsent write to 'a'"));
            foreach (i; 0 .. 4)
                sent();
            assert(binding.running && binding._in_flight_count == 2);
            old_wire.sent.clear();
            old_wire.push("HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\n{\"a\": 7}");
            assert(old_wire.sent.empty && binding._in_flight_count == 2 && e[0].value.asLong == 16);
            settle();
            assert(e[0].value.asLong == 1);

            binding.destroy();
            Collection!ProtocolBinding().update_all();
            old_client.destroy();
            old_wire.destroy();
            client.destroy();
            wire.destroy();
            Collection!HTTPClient().update_all();
            Collection!Stream().update_all();
        }
    }

    unittest
    {
        http_section_kind = register_profile_section("http", &HTTPBindingModule.module_state);
        http_requests_kind = register_profile_root_section("requests", &HTTPBindingModule.module_state);
        static immutable string conf =
            "elements:\n" ~
            "\thttp: status, a, u16\tdesc: a\n" ~
            "\t\twrite: set, a\n" ~
            "\thttp: checked, , u16\tdesc: b\n" ~
            "\t\twrite: checked, b\n" ~
            "\thttp: rooted, a, u16\tdesc: c\n" ~
            "\thttp: pattern, \"a=([0-9]+)\", u16\tdesc: d\n" ~
            "\thttp: blank, \"^$\", str\tdesc: e\n" ~
            "requests:\n" ~
            "\trequest: status, GET, /status\n" ~
            "\trequest: set, POST, \"/set?{key}={value}\"\n" ~
            "\trequest: checked, POST, \"/checked?{key}={value}\"\n" ~
            "\t\troot: payload\n" ~
            "\t\tsuccess: $ok == 1\n" ~
            "\trequest: rooted, GET, /rooted\n" ~
            "\t\troot: payload\n" ~
            "\trequest: pattern, GET, /pattern\n" ~
            "\t\tparse: regex\n" ~
            "\trequest: unparsed, GET, /unparsed\n" ~
            "\t\tparse: none\n" ~
            "\trequest: checked_pattern, GET, /pattern\n" ~
            "\t\tparse: regex\n" ~
            "\t\tsuccess: $ok == 1\n" ~
            "\trequest: checked_unparsed, GET, /unparsed\n" ~
            "\t\tparse: none\n" ~
            "\t\tsuccess: $ok == 1\n" ~
            "\trequest: malformed, GET, /malformed\n" ~
            "\t\tsuccess: $ok ==\n" ~
            "\trequest: leftover, GET, /leftover\n" ~
            "\t\tsuccess: $ok [0] == 1\n" ~
            "\trequest: blank, GET, /blank\n" ~
            "\t\tparse: regex\n" ~
            "\trequest: parameter, GET, /parameter\n" ~
            "\t\tsuccess: {check}\n" ~
            "\trequest: empty, GET, /empty\n" ~
            "\t\tsuccess:\n";
        Profile* profile = parse_profile(conf, "http-contact-test");

        DeviceTable devices;
        DeviceBuilder builder = devices.create("http-contact-test");
        Device device = builder.device;
        builder.commit();

        HTTPClientBinding binding = Collection!HTTPClientBinding().alloc("http-contact-test");
        binding._profile_data = profile;
        binding._bound_device = device;
        scope(exit)
        {
            binding.clear_elements();
            device.remove_online_source(cast(void*)binding);
            binding._bound_device = null;
            binding._profile_data = null;
            free(binding);
        }

        Element[5] e;
        foreach (i, ref element; e)
        {
            HTTPSampleElement* se = &binding._elements.pushBack();
            se.element = &element;
            se.http_index = cast(ushort)i;
            se.desc = desc_by_index(profile.get_section!HTTPElementDesc(http_section_kind, i).desc);
            element.format = se.desc.format;
        }
        const(char)[][1] names = ["check"], values = [""];
        foreach (ushort i; 0 .. 13)
            binding.build_request_state(i, 1000, i == 0 || i == 3 || i == 4 || i == 5 || i == 10, names[], values[]);
        assert(binding._request_states.length == 7, "a check that cannot be made refuses its request");
        values[0] = "$ok == 1";
        binding.build_request_state(11, 1000, false, names[], values[]);
        assert(binding._request_states.length == 8);

        // whether the device is online after a long silence and then nothing but this reply
        bool online(ushort request, const(char)[] body, ushort status = 200)
        {
            binding.note_activity();
            binding._last_activity = getTime() - 31.seconds;
            foreach (i; 0 .. offline_after)
            {
                binding._in_flight_queue[binding._in_flight_head] = request;
                binding._in_flight_count = 1;
                HTTPMessage response;
                response.status_code = status;
                response.content = cast(ubyte[])body;
                response.timestamp = getSysTime();
                binding.on_response(response);
            }
            return device.online_status == OnlineStatus.online;
        }

        // a read is contact if it gives a value
        assert(online(0, `{"a": 1}`) && !online(0, `{"x": 1}`) && !online(0, "OK") && !online(0, ""));
        assert(online(3, `{"payload": {"a": 1}}`) && !online(3, `{"a": 1}`));
        assert(online(4, "a=1") && !online(4, "b=1") && !online(4, "") && !online(10, ""));
        // a write is contact if it is accepted
        assert(online(1, `{"a": 1}`) && online(1, "OK") && online(1, "") && !online(1, `{"a": 1}`, 500));
        assert(online(2, `{"ok": 1}`) && !online(2, `{"ok": 0}`) && !online(2, "OK") && !online(2, ""));
        assert(online(5, "OK") && online(5, "") && !online(5, "", 500));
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

// with hold, only tells whether the value could be applied
bool apply_text_value(Element* element, const(char)[] token, ref const SampleDesc desc, SysTime timestamp, bool hold = false)
{
    const(DataFormat)* fmt = desc.fmt;
    if (fmt.is_text)
    {
        if (hold)
            return true;
        if (element.format == desc.format)
            element.write_sample(token, timestamp);
        else
            element.value(token, timestamp);
        return true;
    }

    ubyte[64] record = void;
    if (fmt.stride > record.length || !parse_record(token, desc, record[0 .. fmt.stride]))
        return false;
    if (hold)
        return true;
    if (element.format == desc.format)
        element.write_record(record[0 .. fmt.stride], timestamp);
    else
        element.value(box_record(record.ptr, *fmt), timestamp);
    return true;
}

bool apply_value(Element* element, ref const Variant val, ref const SampleDesc desc, SysTime timestamp, bool hold = false)
{
    if (val.isNull)
    {
        // clear the element value; is this the correct thing to do?
        if (!hold)
            element.value(Variant(), timestamp);
        return true;
    }

    if (val.isString)
        return apply_text_value(element, val.asString(), desc, timestamp, hold);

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
    return apply_text_value(element, token, desc, timestamp, hold);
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
