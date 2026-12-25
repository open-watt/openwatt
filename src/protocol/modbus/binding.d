module protocol.modbus.binding;

version (modbus):

import urt.array;
import urt.endian;
import urt.log;
import urt.meta : AliasSeq;
import urt.si;
import urt.string;
import urt.time;
import urt.util : align_up, max;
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
        if (_node.get is value)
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

        enum MaxGapSize = 16;

        MonoTime now = getTime();

        size_t i = 0;
        for (; i < elements.length; )
        {
            ushort firstReg = elements[i].register;
            ushort count = elements[i].seqLen;
            immutable ubyte max_span = elements[i].regKind < RegisterType.input_register ? 128 : 125;

            if ((elements[i].flags & 15) || elements[i].sampleTimeMs == ushort.max || now - elements[i].lastUpdate < msecs(elements[i].sampleTimeMs))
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
                if ((elements[j].flags & 15) ||
                    elements[j].sampleTimeMs == ushort.max ||
                    now - elements[j].lastUpdate < msecs(elements[j].sampleTimeMs))
                    continue;

                ushort nextReg = elements[j].register;
                int last = nextReg + elements[j].seqLen;

                if ((elements[j].regKind != elements[i].regKind) ||
                    (last - firstReg > max_span) ||
                    (nextReg >= firstReg + count + MaxGapSize))
                    break;

                count = max(count, cast(ushort)(last - firstReg));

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
        MonoTime write_done;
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

        CommitScope frame = open_commit();
        report_poll(true);

        version (DebugModbusBinding)
            log.tracef("Response: {0}, [{1}{2,04x}:{3}] - {4}", uni_addr, kind, first, count, response_time - request_time);

        ubyte[] data = response.data[1 .. 1 + response_bytes];

        foreach (ref e; elements)
        {
            // require the element's full span; snooped third-party reads may cover it only partially
            if (e.regKind != kind || e.register < first || e.register + e.seqLen > first + count)
                continue;

            if (!_snooping)
            {
                e.flags &= 0xFE;
                // older than a command that is waiting, outstanding or was answered since the poll was requested
                if ((e.flags & 12) || request_time < e.write_done)
                    continue;
                if (e.sampleTimeMs == 0)
                    e.flags |= 2;
            }
            e.lastUpdate = response_time;

            ushort offset = cast(ushort)(e.register - first);
            uint byte_offset = offset*2;
            if (kind <= 1)
            {
                bool value = ((data[offset >> 3] >> (offset & 7)) & 1) != 0;
                e.element.value(Variant(value), cast(SysTime)response_time, &element_changed);
            }
            else
                sample_element(e, data[byte_offset .. byte_offset + e.length], cast(SysTime)response_time, &element_changed);
            bound_commit();

            version (DebugModbusBindingRegs)
                log.tracef("Got reg {0,04x}: {1} = {2}", e.register, e.element.id, e.element.value);
        }
    }

    bool sample_element(ref SampleElement e, const(void)[] wire, SysTime timestamp, Subscriber who = null)
    {
        const(DataFormat)* fmt = e.desc.fmt;
        if (fmt.is_scalar)
        {
            manager.series.Scalar scalar;
            scalar.u = 0;
            if (!sample_record(wire, e.desc, scalar.raw[0 .. fmt.stride]))
                return false;
            if (e.element.format == e.desc.format)
                e.element.write_record(scalar.raw[0 .. fmt.stride], timestamp, who);
            else
                e.element.value(box_record(scalar.raw.ptr, *fmt), timestamp, who);
            return true;
        }
        if (fmt.is_text)
        {
            char[256] buffer = void;
            e.element.value(Variant(sample_text(wire, e.desc, buffer)), timestamp, who);
            return true;
        }
        ubyte[256] record = void;
        if (fmt.stride > record.length || !sample_record(wire, e.desc, record[0 .. fmt.stride]))
            return false;
        e.element.value(box_record(record.ptr, *fmt), timestamp, who);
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
        if (!update.value_ready)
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
        const MonoTime now = getTime();
        foreach (ref ent; elements)
        {
            if (ent.regKind != kind)
                continue;
            if (ent.register < start || ent.register >= cast(uint)start + count)
                continue;
            ent.flags &= ~cast(ubyte)8;
            ent.write_done = now;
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
    unittest
    {
        import urt.mem : alloc, free;

        // an element no single request can carry is refused, the rest of the profile is not
        if (!modbus_reg_section_kind)
            modbus_reg_section_kind = register_profile_section("reg", alloc!ModbusProtocolModule());
        Profile* profile = parse_profile("elements:\n\treg: 40000, str250\tdesc: a\n\treg: 40000, str246, RW\tdesc: b\n\treg: 30000, u16[125]\tdesc: c\n"
            ~ "\treg: 40000, str252\tdesc: d\n\treg: 40000, str248, RW\tdesc: e\n\treg: 40000, str248, W\tdesc: f\n\treg: 30000, u16[130]\tdesc: g\n\treg: 40000, nonsense\tdesc: h\n", "modbus-spans");
        assert(profile);
        scope(exit) free(profile);
        ModbusBinding binding = alloc!ModbusBinding(CID(1));
        scope(exit) free(binding);
        binding._profile_data = profile;
        foreach (i; 0 .. 8)
        {
            Element e;
            assert(binding.add_handler(null, &e, profile.element_desc(i), 0).valid == (i < 3));
        }
        assert(binding.elements[0].seqLen == 125 && binding.elements[1].seqLen == 123 && binding.elements[2].seqLen == 125);
    }
    unittest
    {
        import urt.mem : alloc, free;
        import urt.util : min;
        import router.iface;
        import protocol.modbus.iface : ModbusFrame, ModbusFrameType;

        // a device behind an interface: it answers what it was sent when told to, in the way `reply` says
        static final class ModbusTestDevice : BaseInterface
        {
            enum type_name = "modbus-poll-test-interface";
        nothrow @nogc:

            enum Reply : ubyte { accept, clamp, exception, timeout }

            Reply reply;
            uint writes;
            ushort[2] last_write;       // register and value
            ushort[200] registers;
            ubyte[25] coils;
            ushort widest_read;

            ~this() {}
            this(CID id, ObjectFlags flags = ObjectFlags.none)
            {
                super(collection_type_info!ModbusTestDevice, id, flags);
            }
            void start()
            {
                set_state(State.running);
            }
            override CompletionStatus startup()
                => CompletionStatus.complete;
            override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)*)
            {
                const(ubyte)[] pdu = cast(const(ubyte)[])packet.data;
                assert(_waiting < _requests.length && pdu.length == 5);
                Request* request = &_requests[_waiting++];
                request.header = packet.hdr!ModbusFrame();
                request.pdu[] = pdu[0 .. 5];
                request.callback = callback;
                request.tag = ++_tag;
                if (pdu[0] == FunctionCode.write_single_register)
                {
                    ++writes;
                    last_write[0] = pdu[1 .. 3].bigEndianToNative!ushort;
                    last_write[1] = pdu[3 .. 5].bigEndianToNative!ushort;
                }
                else
                    widest_read = max(widest_read, pdu[3 .. 5].bigEndianToNative!ushort);
                packet_free(packet);
                return request.tag;
            }

            // answers every waiting request, or only those of one function
            void answer(FunctionCode only = cast(FunctionCode)0)
            {
                Request[8] requests = _requests;
                uint waiting = _waiting;
                _waiting = 0;
                foreach (ref request; requests[0 .. waiting])
                {
                    if (only && request.pdu[0] != only)
                        _requests[_waiting++] = request;
                    else
                        answer(request);
                }
            }

        private:
            struct Request
            {
                ModbusFrame header;
                ubyte[5] pdu;
                int tag;
                MessageCallback callback;
            }

            Request[8] _requests;
            uint _waiting;
            ubyte _tag;

            void answer(ref Request request)
            {
                ubyte[252] pdu = void;
                size_t length = 5;
                pdu[0 .. 5] = request.pdu[];
                immutable ushort first = request.pdu[1 .. 3].bigEndianToNative!ushort;
                immutable ushort value = request.pdu[3 .. 5].bigEndianToNative!ushort;
                if (request.pdu[0] == FunctionCode.write_single_register)
                {
                    if (reply == Reply.timeout)
                        return request.callback(request.tag, MessageState.timeout);
                    if (reply == Reply.exception)
                    {
                        pdu[0] = FunctionCode.write_single_register | 0x80;
                        pdu[1] = ExceptionCode.illegal_data_value;
                        length = 2;
                    }
                    else
                        registers[first] = reply == Reply.clamp && value > 45 ? 45 : value;
                }
                else if (request.pdu[0] <= FunctionCode.read_discrete_inputs)
                {
                    pdu[1] = cast(ubyte)((value + 7) / 8);
                    length = 2 + pdu[1];
                    pdu[2 .. length] = coils[0 .. pdu[1]];
                }
                else if (value > 125)
                {
                    pdu[0] |= 0x80;
                    pdu[1] = ExceptionCode.illegal_data_value;
                    length = 2;
                }
                else
                {
                    pdu[1] = cast(ubyte)(value * 2);
                    length = 2 + pdu[1];
                    foreach (i; 0 .. value)
                        pdu[2 + i * 2 .. 4 + i * 2][0 .. 2] = registers[first + i].nativeToBigEndian;
                }
                Packet* packet = alloc_packet!ModbusFrame(cast(const(void)[])pdu[0 .. length]);
                ref ModbusFrame header = packet.hdr!ModbusFrame();
                header = request.header;
                header.type = ModbusFrameType.response;
                header.function_code = pdu[0];
                header.src_address = request.header.dst_address;
                header.dst_address = request.header.src_address;
                dispatch(packet);
            }
        }

        static struct Observer
        {
            Element* voltage, current, limit;
            uint calls, torn;

            void receive(ref const SampleUpdate) nothrow @nogc
            {
                ++calls;
                if (!current.has_value || current.read!ushort() != voltage.read!ushort() + 1)
                    ++torn;
                limit.write_sample(voltage.read!ushort());
            }
        }

        if (!modbus_reg_section_kind)
            modbus_reg_section_kind = register_profile_section("reg", alloc!ModbusProtocolModule());
        Profile* profile = parse_profile("elements:\n\treg: 40000, u16, RW\tdesc: voltage\n\treg: 40001, u16, RW\tdesc: broken\n\treg: 40002, u16, RW\tdesc: current\n\treg: 40010, u16, RW\tdesc: limit\n\treg: 0, bool, RW\tdesc: relay\n\treg: 40020, u16, RW\tdesc: low\n\treg: 40022, u16, RW\tdesc: high\n", "modbus-one-step");
        assert(profile);
        scope(exit) free(profile);

        alias Reply = ModbusTestDevice.Reply;
        ModbusTestDevice wire = Collection!ModbusTestDevice().alloc("modbus-poll-wire");
        Collection!ModbusTestDevice().add(wire);
        wire.start();
        ModbusNode node = Collection!ModbusNode().create("modbus-poll-node");
        node.iface = wire;
        foreach (i; 0 .. 5)
            Collection!ModbusNode().update_all();
        assert(node.running);
        ModbusBinding binding = alloc!ModbusBinding(CID(1));
        binding._profile_data = profile;
        binding._quiet_limit = Duration.zero;
        binding._slave_server = &binding._local_slave;
        binding._local_slave.universal_address = 1;
        binding._node = node;

        Element voltage, broken, current, limit, relay, low, high, plain_a, plain_b;
        foreach (i, e; [&voltage, &broken, &current, &limit, &relay, &low, &high])
            assert(binding.add_handler(null, e, profile.element_desc(i), 0).valid);
        binding.elements[1].length = 0;     // fails to decode between the other two
        binding.subscribe_writable_elements();

        // one turn of the main loop: the device answers what it was asked, and the binding writes what changed
        void turn()
        {
            wire.answer();
            binding.flush_pending_writes();
        }
        void poll(RegisterType type, ushort first, ushort count)
        {
            ModbusPDU request = createMessage_Read(type, first, count);
            assert(node.sendRequest(1, request, &binding.response_handler, &binding.error_handler));
            turn();
        }

        // polled values are not written back
        static immutable ushort[3] first = [10, 0, 11], second = [20, 0, 21];
        wire.registers[0 .. 3] = first[];
        wire.coils[0] = 1;
        poll(RegisterType.holding_register, 0, 3);
        poll(RegisterType.coil, 0, 1);
        assert(voltage.read!ushort() == 10 && current.read!ushort() == 11 && relay.read!bool() && !broken.has_value);
        assert(wire.writes == 0);

        // an observer sees the whole response, and what it writes in reaction reaches the device
        Observer observer = Observer(&voltage, &current, &limit);
        voltage.subscribe(&observer.receive);
        wire.registers[0 .. 3] = second[];
        poll(RegisterType.holding_register, 0, 3);
        assert(observer.calls == 1 && observer.torn == 0);
        assert(wire.writes == 1 && wire.last_write == [10, 20]);
        turn();
        assert(wire.writes == 1 && wire.registers[10] == 20);

        // no scope is left open: the next write is delivered at once and goes to the device
        voltage.write_sample(ushort(30));
        assert(observer.calls == 2);
        voltage.unsubscribe(&observer.receive);
        turn();
        turn();
        assert(wire.writes == 3 && wire.registers[0] == 30 && wire.registers[10] == 30);

        // whatever becomes of an outstanding write, later commands wait for it and only the newest follows, once
        foreach (reply; [Reply.accept, Reply.exception, Reply.timeout])
        {
            wire.reply = reply;
            wire.writes = 0;
            voltage.write_sample(ushort(31));
            binding.flush_pending_writes();
            foreach (ushort v; 32 .. 34)
            {
                voltage.write_sample(v);
                binding.flush_pending_writes();
            }
            assert(wire.writes == 1 && wire.last_write == [0, 31]);
            wire.answer();
            assert(wire.registers[0] == (reply == Reply.accept ? 31 : 33));
            wire.reply = Reply.accept;
            foreach (i; 0 .. 3)
                turn();
            assert(wire.writes == 2 && wire.last_write == [0, 33] && wire.registers[0] == 33);
        }

        // a command survives any poll that overlaps it, and no older value shows meanwhile
        static struct Changes
        {
            Element* element;
            ushort[4] seen;
            uint count;

            void receive(ref const SampleUpdate) nothrow @nogc
            {
                seen[count++] = element.read!ushort();
            }
        }
        enum read = FunctionCode.read_holding_registers, write = FunctionCode.write_single_register;
        void request_poll()
        {
            ModbusPDU request = createMessage_Read(RegisterType.holding_register, 0, 3);
            assert(node.sendRequest(1, request, &binding.response_handler, &binding.error_handler));
        }
        void command(ushort v)
        {
            voltage.write_sample(v);
            binding.flush_pending_writes();
        }
        Changes changes = Changes(&voltage);
        voltage.subscribe(&changes.receive);
        void expect_changes(const(ushort)[] expected)
        {
            assert(changes.seen[0 .. changes.count] == expected);
            changes.count = 0;
        }
        foreach (poll_first; [true, false])
        {
            // the newest command waits behind the outstanding one while the poll is answered
            static immutable ushort[2] both = [50, 51];
            wire.writes = 0;
            request_poll();
            command(50);
            command(51);
            wire.registers[2] = poll_first ? 60 : 61;
            wire.answer(poll_first ? read : write);
            wire.registers[0] = 33;
            wire.answer(poll_first ? write : read);
            assert(voltage.read!ushort() == 51 && current.read!ushort() == wire.registers[2]);
            turn();
            turn();
            assert(wire.writes == 2 && wire.last_write == [0, 51] && wire.registers[0] == 51);
            expect_changes(both[]);

            // nothing waits behind the outstanding command
            static immutable ushort[1] one = [52];
            request_poll();
            command(52);
            wire.registers[0] = 51;
            wire.answer(poll_first ? read : write);
            wire.registers[0] = 51;
            wire.answer(poll_first ? write : read);
            assert(voltage.read!ushort() == 52);
            expect_changes(one[]);

            // the next poll is believed again
            wire.registers[0] = 33;
            poll(RegisterType.holding_register, 0, 3);
            assert(voltage.read!ushort() == 33);
            changes.count = 0;
        }

        // a command that is not sent yet survives too
        static immutable ushort[1] unsent = [53];
        request_poll();
        voltage.write_sample(ushort(53));
        turn();
        turn();
        assert(wire.last_write == [0, 53] && wire.registers[0] == 53);
        expect_changes(unsent[]);

        // a register whose answer was passed over is still due, so what the device made of the command shows at once
        static immutable ushort[2] corrected = [60, 45];
        foreach (ref e; binding.elements)
            e.lastUpdate = MonoTime();
        binding.update();
        wire.reply = Reply.clamp;
        command(60);
        wire.answer(write);
        wire.registers[0] = 53;
        wire.answer();
        wire.registers[0] = 45;
        assert(voltage.read!ushort() == 60);
        binding.update();
        turn();
        assert(voltage.read!ushort() == 45);
        expect_changes(corrected[]);

        // and is not asked for again while a command is outstanding
        command(54);
        foreach (ref e; binding.elements)
            if (e.element is &voltage)
                e.lastUpdate = MonoTime();
        binding.update();
        assert(wire._waiting == 1);
        wire.answer();
        binding.update();
        assert(wire._waiting == 1);
        turn();
        assert(voltage.read!ushort() == 45);
        wire.reply = Reply.accept;
        voltage.unsubscribe(&changes.receive);

        // a poll into history kept in an older format announces the change, which is not a write
        wire.writes = 0;
        current.ensure_history();
        current.format = register_value_format!uint();
        wire.registers[2] = 11;
        poll(RegisterType.holding_register, 0, 3);
        wire.registers[2] = 21;
        poll(RegisterType.holding_register, 0, 3);
        assert(current.record_count == 3 && current.read!uint() == 21 && wire.writes == 0);

        ElementLink link;
        link.tupleof[0].set_element(&high);
        link.tupleof[1].set_element(&low);
        link.resolve();

        // polls the linked registers and expects each poll to cause at most one write, as {register, value}
        void expect_writes(Reply reply, ushort low_value, ushort high_value, const(ushort[2])[] expected)
        {
            wire.reply = reply;
            wire.registers[20] = low_value;
            wire.registers[22] = high_value;
            foreach (i; 0 .. 4)
            {
                wire.writes = 0;
                poll(RegisterType.holding_register, 20, 3);
                turn();
                turn();
                assert(wire.writes == (i < expected.length));
                assert(i >= expected.length || wire.last_write == expected[i]);
            }
        }

        // registers that differ settle on the higher one, and a change to either on the device crosses
        static immutable ushort[2][1] settle = [[20, 20]], low_changed = [[22, 30]], high_changed = [[20, 40]], recovered = [[20, 6]];
        expect_writes(Reply.accept, 10, 20, settle[]);
        assert(low.read!ushort() == 20 && high.read!ushort() == 20);
        expect_writes(Reply.accept, 30, 20, low_changed[]);
        expect_writes(Reply.accept, 30, 40, high_changed[]);

        // a device that stores another value has that carried back
        static immutable ushort[2][2] clamped = [[20, 60], [22, 45]];
        expect_writes(Reply.clamp, 40, 60, clamped[]);
        assert(low.read!ushort() == 45 && high.read!ushort() == 45);

        // the policy for a device that refuses: written again on every poll, back and forth
        static immutable ushort[2][4] refused_policy = [[20, 70], [22, 50], [20, 70], [22, 50]];
        expect_writes(Reply.exception, 50, 70, refused_policy[]);
        expect_writes(Reply.accept, 5, 6, recovered[]);
        expect_writes(Reply.timeout, 50, 70, refused_policy[]);
        link.unlink();
        wire.reply = Reply.accept;

        // a poll into a ring settles with one write to each register that differed
        static struct RingWatch
        {
            uint calls;

            void receive(ref const SampleUpdate) nothrow @nogc
            {
                // fails instead of hanging when values go round the ring
                assert(++calls < 100);
            }
        }
        RingWatch watch;
        plain_a.subscribe(&watch.receive);
        ElementLink[7] ring;
        Element*[7] ends = [&voltage, &current, &limit, &low, &high, &plain_a, &plain_b];
        plain_a.format = register_value_format!ushort();
        plain_b.format = plain_a.format;
        foreach (i, ref l; ring)
        {
            l.tupleof[0].set_element(ends[i]);
            l.tupleof[1].set_element(ends[(i + 1) % 7]);
            l.resolve();
        }
        foreach (i; 0 .. 20)
            turn();
        wire.writes = 0;
        wire.registers[0] = 1;
        wire.registers[2] = 2;
        wire.registers[10] = 3;
        wire.registers[20] = 4;
        wire.registers[22] = 5;
        poll(RegisterType.holding_register, 0, 23);
        foreach (i; 0 .. 8)
            turn();
        assert(wire.writes == 4);
        foreach (r; [0, 2, 10, 20, 22])
            assert(wire.registers[r] == 5);
        foreach (e; ends)
            assert(e.value == Variant(5));
        foreach (ref l; ring)
            l.unlink();
        plain_a.teardown();

        // a response larger than the queue is delivered in more than one step
        static struct CoilCounter
        {
            Element* last;
            uint calls, early;

            void receive(ref const SampleUpdate) nothrow @nogc
            {
                ++calls;
                if (!last.has_value)
                    ++early;
            }
        }
        Element[200] relays;
        CoilCounter coils = CoilCounter(&relays[$ - 1]);
        foreach (i, ref e; relays)
        {
            assert(binding.add_handler(null, &e, profile.element_desc(4), 0).valid);
            binding.elements[$ - 1].register = cast(ushort)i;
            e.subscribe(&coils.receive);
        }
        poll(RegisterType.coil, 0, 200);
        assert(coils.calls == 200 && coils.early > 0 && coils.early < 200);
        foreach (ref e; relays)
            e.teardown();
        binding.elements.resize(7);

        binding.unsubscribe_writable_elements();

        // however the entries lie, a poll takes one read up to the limit of its type and two above it
        foreach (type; [RegisterType.coil, RegisterType.discrete_input, RegisterType.input_register, RegisterType.holding_register])
        {
            immutable bool bits = type < RegisterType.input_register;
            immutable ushort most = bits ? 128 : 125;
            foreach (ushort width; 124 .. 131)
            {
                // side by side, and with gaps that one read reaches over
                foreach (ushort step; [1, 15])
                {
                    Element[131] many;
                    binding.elements.clear();
                    uint n;
                    for (uint reg = 0; reg < width; reg = max(reg + 1, min(reg + step, width - 1)))
                    {
                        assert(binding.add_handler(null, &many[n++], profile.element_desc(bits ? 4 : 0), 0).valid);
                        binding.elements[$ - 1].register = cast(ushort)reg;
                        binding.elements[$ - 1].regKind = type;
                    }
                    wire.widest_read = 0;
                    binding.update();
                    assert(wire._waiting == (width > most ? 2 : 1));
                    assert(wire.widest_read == (width <= most ? width : step == 1 ? most : 121));
                    turn();
                    foreach (ref e; many[0 .. n])
                    {
                        assert(e.has_value);
                        e.teardown();
                    }
                }
            }
        }

        // a short entry inside a longer one does not cut the read short
        Profile* nested = parse_profile("elements:\n\treg: 40000, str20\tdesc: whole\n\treg: 40002, u16\tdesc: part\n", "modbus-nested");
        assert(nested);
        scope(exit) free(nested);
        binding._profile_data = nested;
        binding.elements.clear();
        Element whole, part;
        foreach (i, e; [&whole, &part])
            assert(binding.add_handler(null, e, nested.element_desc(i), 0).valid);
        foreach (ushort letters; [0x4141, 0x4242])
        {
            wire.registers[] = letters;
            foreach (ref e; binding.elements)
                e.lastUpdate = MonoTime();
            binding.update();
            turn();
            assert(whole.value.asString == (letters == 0x4141 ? "AAAAAAAAAAAAAAAAAAAA" : "BBBBBBBBBBBBBBBBBBBB"));
            assert(part.read!ushort() == letters);
        }
        whole.teardown();
        part.teardown();

        binding._node = null;
        node.destroy();
        wire.destroy();
        free(binding);
        current.teardown();
        Collection!ModbusNode().update_all();
        Collection!BaseInterface().update_all();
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
