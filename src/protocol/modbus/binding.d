module protocol.modbus.binding;

version (modbus):

import urt.array;
import urt.endian;
import urt.log;
import urt.meta : AliasSeq;
import urt.si;
import urt.string;
import urt.time;
import urt.util : align_up;
import urt.variant;

import manager;
import manager.base;
import manager.binding;
import manager.collection;
import manager.device;
import manager.element;
import manager.plugin;
import manager.profile;
import manager.sample;
import manager.series;

import protocol.modbus;
import protocol.modbus.node;
import protocol.modbus.message;

import router.iface.packet : PCP, pcp_priority_map;

//version = DebugModbusBinding;
//version = DebugModbusBindingRegs;

nothrow @nogc:

struct ElementDesc_Modbus
{
    ushort reg;
    RegisterType reg_type = RegisterType.holding_register;
    ubyte length;
    ushort desc = ushort.max;
}


final class ModbusBinding : ProfileBinding
{
    alias Properties = AliasSeq!(Prop!("node", node),
                                 Prop!("slave", slave),
                                 Prop!("profile", binding_profile),
                                 Prop!("model", binding_model),
                                 Prop!("serve", serve));
nothrow @nogc:

    ~this() {}

    enum type_name = "mb-binding";
    enum path = "/binding/modbus";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!ModbusBinding, id, flags);
    }

    // Properties...

    final inout(ModbusNode) node() inout pure
        => _node.get;
    final void node(ModbusNode value)
    {
        if (_node.refers_to(value))
            return;
        teardown_node_hooks();
        _node = value;
        mark_set!(typeof(this), "node")();
        restart();
    }

    final ref const(String) slave() const pure
        => _slave_name;
    final void slave(String value)
    {
        if (value == _slave_name)
            return;
        _slave_name = value.move;
        _slave_server = null;
        mark_set!(typeof(this), "slave")();
        restart();
    }

    final ref const(String) binding_profile() const pure
        => _profile_name_explicit;
    final void binding_profile(String value)
    {
        if (value == _profile_name_explicit)
            return;
        _profile_name_explicit = value.move;
        mark_set!(typeof(this), "profile")();
        restart();
    }

    final ref const(String) binding_model() const pure
        => _model_name_explicit;
    final void binding_model(String value)
    {
        if (value == _model_name_explicit)
            return;
        _model_name_explicit = value.move;
        mark_set!(typeof(this), "model")();
        restart();
    }

    final bool serve() const pure
        => _serve;
    final void serve(bool value)
    {
        if (_serve == value)
            return;
        _serve = value;
        mark_set!(typeof(this), "serve")();
        restart();
    }

    // Lifecycle...

    final override bool validate() const pure
    {
        if (!_node.get || _device.empty)
            return false;
        if (_slave_name.empty && _profile_name_explicit.empty)
            return false;
        return true;
    }

    override CompletionStatus startup()
    {
        if (_slave_name.length > 0 && !_slave_server)
        {
            _slave_server = get_module!ModbusProtocolModule.find_server_by_name(_slave_name[]);
            if (!_slave_server)
            {
                // fall through to local-node lookup: slave= may name a ModbusNode whose serving binding has a profile
                ModbusNode local = Collection!ModbusNode().get(_slave_name[]);
                if (local !is null)
                {
                    if (local.address == 0)
                        return CompletionStatus.continue_;
                    foreach (ModbusBinding b; Collection!ModbusBinding().values())
                    {
                        if (b is this || !b._serve || b._profile_name_explicit.empty)
                            continue;
                        if (b._node.get !is local)
                            continue;
                        _local_slave = ServerMap.init;
                        _local_slave.name = _slave_name;
                        _local_slave.local_address = local.address;
                        _local_slave.universal_address = local.address;
                        _local_slave.profile = b._profile_name_explicit;
                        _local_slave.model = b._model_name_explicit;
                        _slave_server = &_local_slave;
                        break;
                    }
                }
            }
            if (!_slave_server)
            {
                log.warning("slave '", _slave_name, "' not found");
                return CompletionStatus.error;
            }
            if (_slave_server.profile.empty)
            {
                log.warning("slave '", _slave_name, "' has no profile");
                return CompletionStatus.error;
            }
        }

        CompletionStatus materialised = materialise();
        if (materialised != CompletionStatus.complete)
            return materialised;

        ModbusNode c = _node.get;
        if (!c || !c.running)
            return CompletionStatus.continue_;

        _snooping = c.isSnooping;
        if (_snooping)
        {
            if (!_slave_server)
            {
                log.warning("snooping requires slave=");
                return CompletionStatus.error;
            }
            c.setSnoopHandler(&snoop_handler);
        }

        if (_serve && !_snooping)
        {
            c.setRequestHandler(&request_handler);
            _serving_active = true;
        }

        c.subscribe(&node_state_change);
        _subscribed = true;

        if (_slave_server)
            subscribe_writable_elements();

        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        unsubscribe_writable_elements();
        teardown_node_hooks();

        elements.clear();
        serve_elements.clear();
        needsSort = true;

        if (_serve_profile_data)
        {
            g_app.release_profile(_serve_profile_data);
            _serve_profile_data = null;
        }
        return super.shutdown();
    }

    override void update()
    {
        if (needsSort)
        {
            import urt.algorithm : qsort;

            qsort!((ref a, ref b) => a.regKind != b.regKind ? (a.regKind < b.regKind ? -1 : 1)
                                                            : (a.register < b.register ? -1 : a.register > b.register ? 1 : 0))(elements[]);
            qsort!((ref a, ref b) => a.regKind != b.regKind ? (a.regKind < b.regKind ? -1 : 1)
                                                            : (a.register < b.register ? -1 : a.register > b.register ? 1 : 0))(serve_elements[]);
            needsSort = false;
        }

        flush_pending_writes();

        if (_snooping || !_slave_server)
            return;

        ModbusNode c = _node.get;

        enum MaxRegs = 128;
        enum MaxGapSize = 16;

        MonoTime now = getTime();

        size_t i = 0;
        for (; i < elements.length; )
        {
            ushort firstReg = elements[i].register;
            ushort count = elements[i].seqLen;

            if ((elements[i].flags & 3) || elements[i].sampleTimeMs == ushort.max || now - elements[i].lastUpdate < msecs(elements[i].sampleTimeMs))
            {
                ++i;
                continue;
            }

            elements[i].flags |= 1;

            PCP batch_pcp = elements[i].pcp;
            bool batch_dei = elements[i].dei;
            ubyte batch_rank = pcp_priority_map[batch_pcp];

            size_t j = i + 1;
            for (; j < elements.length; ++j)
            {
                if ((elements[j].flags & 3) ||
                    elements[j].sampleTimeMs == ushort.max ||
                    now - elements[j].lastUpdate < msecs(elements[j].sampleTimeMs))
                    continue;

                ushort nextReg = elements[j].register;
                int last = nextReg + elements[j].seqLen;

                if ((elements[j].regKind != elements[i].regKind) ||
                    (last - firstReg > MaxRegs) ||
                    (nextReg >= firstReg + count + MaxGapSize))
                    break;

                count = cast(ushort)(last - firstReg);

                ubyte j_rank = pcp_priority_map[elements[j].pcp];
                if (j_rank > batch_rank)
                {
                    batch_rank = j_rank;
                    batch_pcp = elements[j].pcp;
                }
                if (!elements[j].dei)
                    batch_dei = false;

                elements[j].flags |= 1;
            }

            ModbusPDU pdu = createMessage_Read(cast(RegisterType)elements[i].regKind, firstReg, count);
            // rejection invokes error_handler inline, which releases the batch's in-flight flags
            if (!c.sendRequest(_slave_server.universal_address, pdu, &response_handler, &error_handler, 0, retryTime, batch_pcp, batch_dei))
            {
                i = j;
                continue;
            }

            version (DebugModbusBinding)
                log.tracef("Request: {0} [{1}{2,04x}:{3}]", _slave_server.universal_address, elements[i].regKind, firstReg, count);

            i = j;
        }

        version (DebugModbusBinding)
        {
            if (++_diag_counter >= 100)
            {
                _diag_counter = 0;
                uint n_in_flight, n_const;
                foreach (ref e; elements)
                {
                    if (e.flags & 2) ++n_const;
                    else if (e.flags & 1) ++n_in_flight;
                }
                log.debugf("Binding {0}: {1} elements, {2} in-flight, {3} const-done",
                    _slave_server.universal_address, elements.length, n_in_flight, n_const);
            }
        }
    }

protected:
    final override const(char)[] profile_name() const pure
    {
        if (_slave_server)
            return _slave_server.profile[];
        return _profile_name_explicit[];
    }
    final override const(char)[] model_name() const pure
    {
        if (_slave_server)
            return _slave_server.model[];
        return _model_name_explicit[];
    }

    override CompletionStatus materialise()
    {
        _current_pass = Pass.primary;
        CompletionStatus materialised = super.materialise();
        if (materialised != CompletionStatus.complete)
            return materialised;

        if (!_serve_profile_data && _serve && _slave_server && _profile_name_explicit.length > 0 && _profile_name_explicit[] != _slave_server.profile[])
        {
            const(char)[] pname = _profile_name_explicit[];
            materialised = g_app.acquire_profile(pname, _serve_profile_data);
            if (materialised == CompletionStatus.continue_)
                return materialised;
            if (materialised == CompletionStatus.error)
            {
                log.warning(name[], ": failed to load serve profile '", pname, "'");
                return materialised;
            }
            const(char)[] serve_model = _model_name_explicit[];
            _current_pass = Pass.serve;
            create_device_from_profile(*_serve_profile_data, serve_model, _device[], null, &attach_element);
        }

        return CompletionStatus.complete;
    }

    final override FormatId add_handler(Device device, Element* e, ref const ElementDesc desc, ubyte)
    {
        import protocol.modbus : modbus_mb_section_kind, modbus_reg_section_kind;

        if (desc.kind != modbus_reg_section_kind && desc.kind != modbus_mb_section_kind)
            return FormatId.invalid;
        Profile* prof = _current_pass == Pass.serve ? _serve_profile_data : _profile_data;
        ref const ElementDesc_Modbus mb = prof.get_section!ElementDesc_Modbus(desc.kind, desc.element);
        if (mb.desc == ushort.max)
            return FormatId.invalid;
        SampleDesc sample_desc = desc_by_index(mb.desc);
        if (!e.format.valid)
            e.format = sample_desc.format;

        add_register_entry(e, desc, mb, sample_desc);
        return sample_desc.format;
    }
private:

    enum Pass : ubyte { primary, serve }

    alias Access = manager.element.Access;

    struct SampleElement
    {
        MonoTime lastUpdate;
        ushort register;
        ubyte regKind;
        ubyte flags; // 1 - in-flight (poll), 2 - constant-sampled, 4 - dirty (write pending), 8 - in-flight (write)
        ushort sampleTimeMs;
        PCP pcp;
        bool dei;
        Element* element;
        ubyte length;
        SampleDesc desc;
        Access access;
        ubyte seqLen() const pure nothrow @nogc
            => regKind < cast(ubyte)RegisterType.input_register ? 1 : cast(ubyte)(length / 2);
    }

    ObjectRef!ModbusNode _node;
    String _slave_name;
    ServerMap* _slave_server;
    ServerMap _local_slave; // HACK: synthesized when slave= resolves to a local ModbusNode
    String _profile_name_explicit;
    String _model_name_explicit;
    bool _serve;

    Profile* _serve_profile_data;
    Pass _current_pass;

    bool _subscribed;
    bool _snooping;
    bool _serving_active;
    bool _writing_from_poll;
    bool _elements_subscribed;
    bool _has_dirty;

    Array!SampleElement elements;
    Array!SampleElement serve_elements;
    ushort retryTime = 500;
    bool needsSort = true;

    version (DebugModbusBinding)
        ubyte _diag_counter;

    void add_register_entry(Element* element, ref const ElementDesc desc, ref const ElementDesc_Modbus reg_info,
                            SampleDesc sample_desc)
    {
        Array!SampleElement* dest = _current_pass == Pass.serve ? &serve_elements : &elements;
        SampleElement* e = &dest.pushBack();
        e.element = element;
        e.register = reg_info.reg;
        e.regKind = reg_info.reg_type;
        e.length = reg_info.length;
        e.desc = sample_desc;
        e.access = cast(Access)desc.access;
        if (_current_pass == Pass.primary)
        {
            switch (desc.update_frequency)
            {
                case Frequency.realtime:       e.sampleTimeMs = 1;           e.pcp = PCP.bk; e.dei = true;  break;
                case Frequency.high:           e.sampleTimeMs = 1_000;       e.pcp = PCP.bk; e.dei = false; break;
                case Frequency.medium:         e.sampleTimeMs = 10_000;      e.pcp = PCP.be; e.dei = false; break;
                case Frequency.low:            e.sampleTimeMs = 60_000;      e.pcp = PCP.ee; e.dei = false; break;
                case Frequency.constant:       e.sampleTimeMs = 0;           e.pcp = PCP.ca; e.dei = false; break;
                case Frequency.configuration:  e.sampleTimeMs = 0;           e.pcp = PCP.ca; e.dei = false; break;
                case Frequency.on_demand:      e.sampleTimeMs = ushort.max;  e.pcp = PCP.ca; e.dei = false; break;
                default: assert(false);
            }
        }
        needsSort = true;
    }

    ref Array!SampleElement serving_entries() return
    {
        return serve_elements.length > 0 ? serve_elements : elements;
    }

    void teardown_node_hooks()
    {
        if (_elements_subscribed)
            unsubscribe_writable_elements();
        if (_subscribed)
        {
            _node.unsubscribe(&node_state_change);
            _subscribed = false;
        }
        if (_snooping)
        {
            if (_node.get)
                _node.setSnoopHandler(null);
            _snooping = false;
        }
        if (_serving_active)
        {
            if (_node.get)
                _node.setRequestHandler(null);
            _serving_active = false;
        }
    }

    void node_state_change(ActiveObject obj, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
        else if (signal == StateSignal.destroyed)
            _subscribed = false;
    }

    void response_handler(ref const ModbusPDU request, ref ModbusPDU response, MonoTime request_time, MonoTime response_time)
    {
        const ubyte uni_addr = _slave_server.universal_address;
        ubyte kind = request.function_code == FunctionCode.read_holding_registers ? 4 :
                     request.function_code == FunctionCode.read_input_registers ? 3 :
                     request.function_code == FunctionCode.read_discrete_inputs ? 1 :
                     request.function_code == FunctionCode.read_coils ? 0 : ubyte.max;
        if (kind == ubyte.max)
            return; // snooped busses carry write traffic too; only read responses hold data we can sample
        ushort first = request.data[0..2].bigEndianToNative!ushort;
        ushort count = request.data[2..4].bigEndianToNative!ushort;

        if (response.function_code & 0x80)
        {
            const ubyte ex = response.data.length >= 1 ? response.data[0] : 0;
            const ex_name = get_exception_code_string(cast(ExceptionCode)ex);
            log.warningf("exception from {0} for fc={1} reg={2} count={3}: {4} ({5})",
                uni_addr, cast(ubyte)request.function_code, first, count, ex_name ? ex_name : "unknown", ex);
            release_in_flight(kind, first, count);
            report_poll(false);
            return;
        }
        if (response.function_code != request.function_code)
        {
            log.warningf("function code mismatch from {0} expected={1} got={2}",
                uni_addr, cast(ubyte)request.function_code, cast(ubyte)response.function_code);
            release_in_flight(kind, first, count);
            report_poll(false);
            return;
        }
        if (response.data.length == 0)
        {
            log.warningf("empty response from {0} for fc={1} reg={2} count={3}",
                uni_addr, cast(ubyte)request.function_code, first, count);
            release_in_flight(kind, first, count);
            report_poll(false);
            return;
        }
        ushort response_bytes = response.data[0];
        if (response_bytes + 1 > response.data.length)
        {
            log.warningf("truncated response from {0} for fc={1} reg={2} count={3}: PDU byte_count={4} but only {5} data bytes in frame",
                uni_addr, cast(ubyte)request.function_code, first, count, response_bytes, response.data.length - 1);
            release_in_flight(kind, first, count);
            report_poll(false);
            return;
        }
        if ((kind < 2 && response_bytes * 8 != count.align_up(8)) || (kind > 2 && response_bytes / 2 != count))
        {
            log.warningf("short response from {0} for fc={1} reg={2} count={3}: got {4} bytes (expected {5})",
                uni_addr, cast(ubyte)request.function_code, first, count, response_bytes, count*2);
            release_in_flight(kind, first, count);
            report_poll(false);
            return;
        }

        report_poll(true);

        version (DebugModbusBinding)
            log.tracef("Response: {0}, [{1}{2,04x}:{3}] - {4}", uni_addr, kind, first, count, response_time - request_time);

        ubyte[] data = response.data[1 .. 1 + response_bytes];

        foreach (ref e; elements)
        {
            // require the element's full span; snooped third-party reads may cover it only partially
            if (e.regKind != kind || e.register < first || e.register + e.seqLen > first + count)
                continue;

            e.lastUpdate = response_time;

            if (!_snooping)
            {
                e.flags &= 0xFE;
                if (e.sampleTimeMs == 0)
                    e.flags |= 2;
            }

            ushort offset = cast(ushort)(e.register - first);
            uint byte_offset = offset*2;
            if (kind <= 1)
            {
                bool value = ((data[offset >> 3] >> (offset & 7)) & 1) != 0;
                _writing_from_poll = true;
                e.element.value(Variant(value), cast(SysTime)response_time);
                _writing_from_poll = false;
            }
            else
            {
                _writing_from_poll = true;
                sample_element(e, data[byte_offset .. byte_offset + e.length], cast(SysTime)response_time);
                _writing_from_poll = false;
            }

            version (DebugModbusBindingRegs)
                log.tracef("Got reg {0,04x}: {1} = {2}", e.register, e.element.id, e.element.value);
        }
    }

    bool sample_element(ref SampleElement e, const(void)[] wire, SysTime timestamp)
    {
        const(DataFormat)* fmt = e.desc.fmt;
        if (fmt.is_scalar)
        {
            manager.series.Scalar scalar;
            scalar.u = 0;
            if (!sample_record(wire, e.desc, scalar.raw[0 .. fmt.stride]))
                return false;
            if (e.element.format == e.desc.format)
                e.element.write_record(scalar.raw[0 .. fmt.stride], timestamp);
            else
                e.element.value(box_record(scalar.raw.ptr, *fmt), timestamp);
            return true;
        }
        if (fmt.is_text)
        {
            char[256] buffer = void;
            e.element.value(Variant(sample_text(wire, e.desc, buffer)), timestamp);
            return true;
        }
        ubyte[256] record = void;
        if (fmt.stride > record.length || !sample_record(wire, e.desc, record[0 .. fmt.stride]))
            return false;
        e.element.value(box_record(record.ptr, *fmt), timestamp);
        return true;
    }

    bool emit_element(ref SampleElement e, void[] wire)
    {
        if (!e.element.has_value)
            return false;
        const(DataFormat)* fmt = e.desc.fmt;
        Variant value = e.element.value();
        if (fmt.is_text)
            return value.isString && emit_text(value.asString, e.desc, wire);
        if (fmt.is_scalar)
        {
            manager.series.Scalar scalar;
            return unbox_scalar(value, *fmt, scalar)
                && emit_record(scalar.raw[0 .. fmt.stride], e.desc, wire);
        }
        if (value.isBuffer)
        {
            const(void)[] record = value.asBuffer;
            return record.length == fmt.stride && emit_record(record, e.desc, wire);
        }
        return false;
    }

    void error_handler(ModbusErrorType errorType, ref const ModbusPDU request, MonoTime request_time)
    {
        if (errorType != ModbusErrorType.Retrying)
            report_poll(false);

        ubyte kind = request.function_code == FunctionCode.read_holding_registers ? 4 :
                     request.function_code == FunctionCode.read_input_registers ? 3 :
                     request.function_code == FunctionCode.read_discrete_inputs ? 1 :
                     request.function_code == FunctionCode.read_coils ? 0 : ubyte.max;
        ushort first = request.data[0..2].bigEndianToNative!ushort;
        ushort count = request.data[2..4].bigEndianToNative!ushort;

        version (DebugModbusBinding)
        {
            const(char)[] label = errorType == ModbusErrorType.Retrying ? "Retrying" :
                                  errorType == ModbusErrorType.Timeout ? "Timeout" : "Failed";
            log.debugf("{4}: [{0}{1,04x}:{2}] - {3}", kind, first, count, getTime()-request_time, label);
        }

        release_in_flight(kind, first, count);
    }

    void release_in_flight(ubyte kind, ushort first, ushort count)
    {
        if (_snooping)
            return;
        foreach (ref e; elements)
        {
            if (e.regKind != kind || e.register < first || e.register >= first + count)
                continue;
            e.flags &= 0xFE;
        }
    }

    void snoop_handler(ubyte server_addr, ref const ModbusPDU request, ref ModbusPDU response, MonoTime request_time, MonoTime response_time)
    {
        if (server_addr != _slave_server.universal_address)
            return;

        response_handler(request, response, request_time, response_time);
    }


    void request_handler(ubyte master_addr, ushort seq, ref const ModbusPDU request, MonoTime now)
    {
        ModbusPDU response;
        ExceptionCode ex = handle_request(request, response);
        if (ex != ExceptionCode.none)
        {
            ubyte[1] buf = [cast(ubyte)ex];
            response = ModbusPDU(cast(FunctionCode)(request.function_code | 0x80), buf[]);
        }
        if (auto c = _node.get)
            c.sendResponse(master_addr, seq, response);
    }

    ExceptionCode handle_request(ref const ModbusPDU req, ref ModbusPDU resp)
    {
        switch (req.function_code)
        {
            case FunctionCode.read_coils:
                return handle_read_bits(req, resp, RegisterType.coil);
            case FunctionCode.read_discrete_inputs:
                return handle_read_bits(req, resp, RegisterType.discrete_input);
            case FunctionCode.read_input_registers:
                return handle_read_regs(req, resp, RegisterType.input_register);
            case FunctionCode.read_holding_registers:
                return handle_read_regs(req, resp, RegisterType.holding_register);
            case FunctionCode.write_single_register:
                return handle_write_single_reg(req, resp);
            case FunctionCode.write_multiple_registers:
                return handle_write_multi_regs(req, resp);
            case FunctionCode.write_single_coil:
                return handle_write_single_coil(req, resp);
            case FunctionCode.write_multiple_coils:
                return handle_write_multi_coils(req, resp);
            default:
                return ExceptionCode.illegal_function;
        }
    }

    ExceptionCode handle_read_regs(ref const ModbusPDU req, ref ModbusPDU resp, RegisterType kind)
    {
        if (req.data.length < 4)
            return ExceptionCode.illegal_data_value;
        ushort start = req.data[0..2].bigEndianToNative!ushort;
        ushort count = req.data[2..4].bigEndianToNative!ushort;
        if (count < 1 || count > 125)
            return ExceptionCode.illegal_data_value;

        const ubyte byte_count = cast(ubyte)(count * 2);
        ubyte[1 + 250] tmpbuf;
        tmpbuf[0] = byte_count;
        // gaps in the served map come back as 0xFFFF, matching real-device convention
        for (size_t i = 0; i < byte_count; ++i)
            tmpbuf[1 + i] = 0xFF;

        bool any_overlap = false;
        auto ref entries = serving_entries();
        foreach (ref ent; entries)
        {
            if (ent.regKind != cast(ubyte)kind)
                continue;
            if (ent.register < start)
                continue;
            ushort end = cast(ushort)(ent.register + ent.seqLen);
            if (end > cast(uint)start + count)
                continue;
            const uint byte_offset = (ent.register - start) * 2;
            if (!emit_element(ent, tmpbuf[1 + byte_offset .. 1 + byte_offset + ent.length]))
                return ExceptionCode.slave_device_failure;
            any_overlap = true;
        }
        if (!any_overlap)
            return ExceptionCode.illegal_data_address;

        resp = ModbusPDU(req.function_code, tmpbuf[0 .. 1 + byte_count]);
        return ExceptionCode.none;
    }

    ExceptionCode handle_read_bits(ref const ModbusPDU req, ref ModbusPDU resp, RegisterType kind)
    {
        if (req.data.length < 4)
            return ExceptionCode.illegal_data_value;
        ushort start = req.data[0..2].bigEndianToNative!ushort;
        ushort count = req.data[2..4].bigEndianToNative!ushort;
        if (count < 1 || count > 2000)
            return ExceptionCode.illegal_data_value;

        const ubyte byte_count = cast(ubyte)((count + 7) / 8);
        ubyte[1 + 250] tmpbuf;
        tmpbuf[0] = byte_count;
        for (size_t i = 0; i < byte_count; ++i)
            tmpbuf[1 + i] = 0;

        bool any_overlap = false;
        auto ref entries = serving_entries();
        foreach (ref ent; entries)
        {
            if (ent.regKind != cast(ubyte)kind)
                continue;
            if (ent.register < start || ent.register >= cast(uint)start + count)
                continue;
            if (!ent.element.has_value)
                return ExceptionCode.slave_device_failure;
            const ushort bit_index = cast(ushort)(ent.register - start);
            if (ent.element.value.asBool)
                tmpbuf[1 + (bit_index >> 3)] |= cast(ubyte)(1 << (bit_index & 7));
            any_overlap = true;
        }
        if (!any_overlap)
            return ExceptionCode.illegal_data_address;

        resp = ModbusPDU(req.function_code, tmpbuf[0 .. 1 + byte_count]);
        return ExceptionCode.none;
    }

    ExceptionCode handle_write_single_reg(ref const ModbusPDU req, ref ModbusPDU resp)
    {
        if (req.data.length < 4)
            return ExceptionCode.illegal_data_value;
        ushort reg = req.data[0..2].bigEndianToNative!ushort;

        SampleElement* ent = find_serve_entry(cast(ubyte)RegisterType.holding_register, reg);
        if (!ent || ent.seqLen != 1)
            return ExceptionCode.illegal_data_address;
        if (!(ent.access & Access.write))
            return ExceptionCode.illegal_function;

        if (!sample_element(*ent, req.data[2 .. 2 + ent.length], getSysTime()))
            return ExceptionCode.illegal_data_value;
        flush_pending_writes();

        resp = ModbusPDU(FunctionCode.write_single_register, req.data[0..4]);
        return ExceptionCode.none;
    }

    ExceptionCode handle_write_multi_regs(ref const ModbusPDU req, ref ModbusPDU resp)
    {
        if (req.data.length < 5)
            return ExceptionCode.illegal_data_value;
        ushort start = req.data[0..2].bigEndianToNative!ushort;
        ushort count = req.data[2..4].bigEndianToNative!ushort;
        ubyte byte_count = req.data[4];
        if (count < 1 || count > 123 || byte_count != count * 2 || req.data.length < 5 + byte_count)
            return ExceptionCode.illegal_data_value;

        // first pass: refuse the whole write if any in-range entry is read-only
        bool any_overlap = false;
        auto ref entries = serving_entries();
        foreach (ref ent; entries)
        {
            if (ent.regKind != cast(ubyte)RegisterType.holding_register)
                continue;
            if (ent.register < start)
                continue;
            ushort end = cast(ushort)(ent.register + ent.seqLen);
            if (end > cast(uint)start + count)
                continue;
            if (!(ent.access & Access.write))
                return ExceptionCode.illegal_function;
            any_overlap = true;
        }
        if (!any_overlap)
            return ExceptionCode.illegal_data_address;

        const ubyte[] payload = req.data[5 .. 5 + byte_count];
        const SysTime ts = getSysTime();
        foreach (ref ent; entries)
        {
            if (ent.regKind != cast(ubyte)RegisterType.holding_register)
                continue;
            if (ent.register < start)
                continue;
            ushort end = cast(ushort)(ent.register + ent.seqLen);
            if (end > cast(uint)start + count)
                continue;
            const uint byte_offset = (ent.register - start) * 2;
            if (!sample_element(ent, payload[byte_offset .. byte_offset + ent.length], ts))
                return ExceptionCode.illegal_data_value;
        }
        flush_pending_writes();

        resp = ModbusPDU(FunctionCode.write_multiple_registers, req.data[0..4]);
        return ExceptionCode.none;
    }

    ExceptionCode handle_write_single_coil(ref const ModbusPDU req, ref ModbusPDU resp)
    {
        if (req.data.length < 4)
            return ExceptionCode.illegal_data_value;
        ushort reg = req.data[0..2].bigEndianToNative!ushort;
        ushort raw = req.data[2..4].bigEndianToNative!ushort;
        if (raw != 0x0000 && raw != 0xFF00)
            return ExceptionCode.illegal_data_value;

        SampleElement* ent = find_serve_entry(cast(ubyte)RegisterType.coil, reg);
        if (!ent)
            return ExceptionCode.illegal_data_address;
        if (!(ent.access & Access.write))
            return ExceptionCode.illegal_function;

        ent.element.value(Variant(raw == 0xFF00), getSysTime());
        flush_pending_writes();

        resp = ModbusPDU(FunctionCode.write_single_coil, req.data[0..4]);
        return ExceptionCode.none;
    }

    ExceptionCode handle_write_multi_coils(ref const ModbusPDU req, ref ModbusPDU resp)
    {
        if (req.data.length < 5)
            return ExceptionCode.illegal_data_value;
        ushort start = req.data[0..2].bigEndianToNative!ushort;
        ushort count = req.data[2..4].bigEndianToNative!ushort;
        ubyte byte_count = req.data[4];
        if (count < 1 || count > 1968 || byte_count != (count + 7) / 8 || req.data.length < 5 + byte_count)
            return ExceptionCode.illegal_data_value;

        bool any_overlap = false;
        auto ref entries = serving_entries();
        foreach (ref ent; entries)
        {
            if (ent.regKind != cast(ubyte)RegisterType.coil)
                continue;
            if (ent.register < start || ent.register >= cast(uint)start + count)
                continue;
            if (!(ent.access & Access.write))
                return ExceptionCode.illegal_function;
            any_overlap = true;
        }
        if (!any_overlap)
            return ExceptionCode.illegal_data_address;

        const ubyte[] payload = req.data[5 .. 5 + byte_count];
        const SysTime ts = getSysTime();
        foreach (ref ent; entries)
        {
            if (ent.regKind != cast(ubyte)RegisterType.coil)
                continue;
            if (ent.register < start || ent.register >= cast(uint)start + count)
                continue;
            const ushort bit_index = cast(ushort)(ent.register - start);
            const bool b = ((payload[bit_index >> 3] >> (bit_index & 7)) & 1) != 0;
            ent.element.value(Variant(b), ts);
        }
        flush_pending_writes();

        resp = ModbusPDU(FunctionCode.write_multiple_coils, req.data[0..4]);
        return ExceptionCode.none;
    }

    SampleElement* find_serve_entry(ubyte kind, ushort reg)
    {
        auto ref entries = serving_entries();
        foreach (ref ent; entries)
        {
            if (ent.regKind == kind && ent.register == reg)
                return &ent;
        }
        return null;
    }


    void subscribe_writable_elements()
    {
        if (_elements_subscribed)
            return;
        foreach (ref ent; elements)
        {
            if (ent.regKind != cast(ubyte)RegisterType.holding_register && ent.regKind != cast(ubyte)RegisterType.coil)
                continue;
            if (!(ent.access & Access.write))
                continue;
            ent.element.subscribe(&element_changed);
        }
        _elements_subscribed = true;
    }

    void unsubscribe_writable_elements()
    {
        if (!_elements_subscribed)
            return;
        foreach (ref ent; elements)
        {
            if (ent.regKind != cast(ubyte)RegisterType.holding_register && ent.regKind != cast(ubyte)RegisterType.coil)
                continue;
            if (!(ent.access & Access.write))
                continue;
            ent.element.unsubscribe(&element_changed);
        }
        _elements_subscribed = false;
    }

    void element_changed(ref const SampleUpdate update)
    {
        if (_writing_from_poll)
            return;
        if (!_node.get || !_slave_server)
            return;
        foreach (ref ent; elements)
        {
            if (ent.element !is update.element)
                continue;
            ent.flags |= 4;
            _has_dirty = true;
            break;
        }
    }

    void flush_pending_writes()
    {
        if (!_has_dirty)
            return;

        ModbusNode c = _node.get;
        if (!c || !_slave_server)
        {
            foreach (ref ent; elements)
                ent.flags &= ~cast(ubyte)4;
            _has_dirty = false;
            return;
        }

        // elements are sorted by (kind, register); walk dirty entries gathering adjacent runs.
        // entries with bit 8 (write in-flight) are deferred until their previous write completes.
        bool any_blocked = false;
        size_t i = 0;
        while (i < elements.length)
        {
            if (!(elements[i].flags & 4))
            {
                ++i;
                continue;
            }
            if (elements[i].flags & 8)
            {
                any_blocked = true;
                ++i;
                continue;
            }
            const ubyte kind = elements[i].regKind;
            const ushort first_reg = elements[i].register;
            size_t run_start = i;
            ushort total_words = elements[i].seqLen;
            elements[i].flags = cast(ubyte)((elements[i].flags & ~4) | 8);
            ++i;
            if (kind == cast(ubyte)RegisterType.holding_register)
            {
                while (i < elements.length
                       && (elements[i].flags & 4)
                       && !(elements[i].flags & 8)
                       && elements[i].regKind == kind
                       && elements[i].register == cast(ushort)(first_reg + total_words)
                       && total_words + elements[i].seqLen <= 123)
                {
                    total_words = cast(ushort)(total_words + elements[i].seqLen);
                    elements[i].flags = cast(ubyte)((elements[i].flags & ~4) | 8);
                    ++i;
                }
            }
            else if (kind == cast(ubyte)RegisterType.coil)
            {
                while (i < elements.length
                       && (elements[i].flags & 4)
                       && !(elements[i].flags & 8)
                       && elements[i].regKind == kind
                       && elements[i].register == cast(ushort)(first_reg + (i - run_start))
                       && (i - run_start + 1) <= 1968)
                {
                    elements[i].flags = cast(ubyte)((elements[i].flags & ~4) | 8);
                    ++i;
                }
            }
            emit_write_run(c, kind, first_reg, elements[run_start .. i]);
        }
        // keep _has_dirty set if some entries were blocked by in-flight writes; they'll flush again
        // once the response/error handler clears their in-flight bit and the next update() ticks.
        _has_dirty = any_blocked;
    }

    void emit_write_run(ModbusNode c, ubyte kind, ushort first_reg, SampleElement[] run)
    {
        if (kind == cast(ubyte)RegisterType.holding_register)
        {
            ushort[123] words = void;
            size_t word_idx = 0;
            ubyte[256] buf = void;
            foreach (ref ent; run)
            {
                const ubyte word_count = ent.seqLen;
                buf[0 .. word_count * 2] = 0;
                if (!emit_element(ent, buf[0 .. word_count * 2]))
                {
                    // abandoning the run; clear the in-flight bits or these elements can never write again
                    foreach (ref r; run)
                        r.flags &= ~cast(ubyte)8;
                    log.warning("can't encode value for reg ", ent.register, "; write dropped");
                    return;
                }
                for (size_t j = 0; j < word_count; ++j)
                    words[word_idx++] = cast(ushort)((buf[j*2] << 8) | buf[j*2 + 1]);
            }
            ModbusPDU pdu;
            if (word_idx == 1)
                pdu = createMessage_Write(RegisterType.holding_register, first_reg, words[0]);
            else
                pdu = createMessage_Write(RegisterType.holding_register, first_reg, words[0 .. word_idx]);
            c.sendRequest(_slave_server.universal_address, pdu, &write_response_handler, &write_error_handler);
        }
        else if (kind == cast(ubyte)RegisterType.coil)
        {
            if (run.length == 1)
            {
                const ushort v = run[0].element.value.asBool ? cast(ushort)1 : cast(ushort)0;
                ModbusPDU pdu = createMessage_Write(RegisterType.coil, first_reg, v);
                c.sendRequest(_slave_server.universal_address, pdu, &write_response_handler, &write_error_handler);
            }
            else
            {
                ubyte[1968 / 8] packed = 0;
                const size_t byte_count = (run.length + 7) / 8;
                foreach (j, ref ent; run)
                {
                    if (ent.element.value.asBool)
                        packed[j >> 3] |= cast(ubyte)(1 << (j & 7));
                }
                ModbusPDU pdu = createMessage_WriteCoils(first_reg, packed[0 .. byte_count], cast(ushort)run.length);
                c.sendRequest(_slave_server.universal_address, pdu, &write_response_handler, &write_error_handler);
            }
        }
    }

    void write_response_handler(ref const ModbusPDU req, ref ModbusPDU resp, MonoTime, MonoTime)
    {
        clear_write_in_flight(req);
        if (resp.function_code & 0x80)
            log.warning(name[], ": upstream write exception ", cast(ubyte)(resp.data.length >= 1 ? resp.data[0] : 0));
    }

    void write_error_handler(ModbusErrorType ty, ref const ModbusPDU req, MonoTime)
    {
        if (ty == ModbusErrorType.Failed || ty == ModbusErrorType.Timeout)
        {
            clear_write_in_flight(req);
            log.warning(name[], ": upstream write failed");
        }
    }

    void clear_write_in_flight(ref const ModbusPDU req)
    {
        ubyte kind;
        ushort count;
        switch (req.function_code)
        {
            case FunctionCode.write_single_register:
                kind = cast(ubyte)RegisterType.holding_register;
                count = 1;
                break;
            case FunctionCode.write_multiple_registers:
                kind = cast(ubyte)RegisterType.holding_register;
                count = req.data[2..4].bigEndianToNative!ushort;
                break;
            case FunctionCode.write_single_coil:
                kind = cast(ubyte)RegisterType.coil;
                count = 1;
                break;
            case FunctionCode.write_multiple_coils:
                kind = cast(ubyte)RegisterType.coil;
                count = req.data[2..4].bigEndianToNative!ushort;
                break;
            default:
                return;
        }
        const ushort start = req.data[0..2].bigEndianToNative!ushort;
        foreach (ref ent; elements)
        {
            if (ent.regKind != kind)
                continue;
            if (ent.register < start || ent.register >= cast(uint)start + count)
                continue;
            ent.flags &= ~cast(ubyte)8;
            if (ent.flags & 4)
                _has_dirty = true;  // re-arm so next update() ticks the deferred dirty bits
        }
    }
    unittest
    {
        import urt.mem : alloc, free;

        if (!modbus_reg_section_kind)
            modbus_reg_section_kind = register_profile_section("reg", alloc!ModbusProtocolModule());
        Profile* profile = parse_profile("elements:\n\treg: 40000, u16\tdesc: level\n", "modbus-first-sample");
        assert(profile);
        scope(exit) free(profile);
        ModbusBinding binding = alloc!ModbusBinding(CID(1));
        scope(exit) free(binding);
        binding._profile_data = profile;
        binding._quiet_limit = Duration.zero;
        binding._slave_server = &binding._local_slave;

        Element level;
        assert(binding.add_handler(null, &level, profile.element_desc(0), 0).valid);
        assert(!level.has_value && level.record_update() == SysTime());

        ubyte[4] request_bytes = [0, 0, 0, 1];
        ubyte[3] response_bytes = [2, 0, 0];
        ModbusPDU request = ModbusPDU(FunctionCode.read_holding_registers, request_bytes[]);
        ModbusPDU response = ModbusPDU(FunctionCode.read_holding_registers, response_bytes[]);
        MonoTime now = getTime();
        binding.response_handler(request, response, now, now);
        assert(level.has_value && level.record_value().asLong == 0);
    }
}

unittest
{
    import urt.mem : alloc, free;

    import manager.sample.wire : WireFlags, WireKind, WireLayout;

    ModbusBinding binding = alloc!ModbusBinding(CID(1));
    scope(exit) free(binding);
    Element coil, word;
    coil.format = register_value_format!bool();
    word.format = register_value_format!ushort();
    ModbusBinding.SampleElement entry;
    entry.regKind = cast(ubyte)RegisterType.coil;
    entry.element = &coil;
    binding.elements ~= entry;
    entry.regKind = cast(ubyte)RegisterType.holding_register;
    entry.element = &word;
    entry.length = 2;
    entry.desc = SampleDesc(WireLayout(WireKind.unsigned_, 16, 0, WireFlags.reverse), 1, word.format);
    binding.elements ~= entry;

    ubyte[4] address = [0, 0, 0, 1];
    auto read_coil = ModbusPDU(FunctionCode.read_coils, address[]);
    auto read_word = ModbusPDU(FunctionCode.read_holding_registers, address[]);
    ModbusPDU response;
    assert(binding.handle_request(read_coil, response) == ExceptionCode.slave_device_failure);
    assert(binding.handle_request(read_word, response) == ExceptionCode.slave_device_failure);
    coil.write_sample(false);
    word.write_sample(ushort(0));
    assert(binding.handle_request(read_coil, response) == ExceptionCode.none && response.data[1] == 0);
    assert(binding.handle_request(read_word, response) == ExceptionCode.none && response.data[1] == 0 && response.data[2] == 0);
}
