module protocol.modbus.request;

version (modbus_request):

import urt.conv;
import urt.endian;
import urt.mem;
import urt.meta.nullable;
import urt.string;
import urt.time;

import manager;
import manager.collection;
import manager.console.command;
import manager.console.session;
import manager.plugin;

import protocol.modbus;
import protocol.modbus.message;
import protocol.modbus.node;

nothrow @nogc:


struct ModbusRequestModule
{
    mixin DeclareStaticModule!"protocol.mb.request";
    static __gshared ModbusRequestModule module_state;
nothrow @nogc:

    void init()
    {
        g_app.console.register_command!(request_raw, "raw")("/protocol/modbus/node/request", &this);
        g_app.console.register_command!(request_read, "read")("/protocol/modbus/node/request", &this);
        g_app.console.register_command!(request_write, "write")("/protocol/modbus/node/request", &this);
        g_app.console.register_command!(request_read_device_id, "read-device-id")("/protocol/modbus/node/request", &this);
    }

    ModbusRequestState sendRequest(Session session, const(char)[] client, const(char)[] slave, ref ModbusPDU msg)
    {
        ubyte addr;
        ModbusNode c = lookupClientAndAddress(session, client, slave, addr);
        if (!c)
            return null;

        ModbusRequestState state = alloc!ModbusRequestState(session, slave);
        c.sendRequest(addr, msg, &state.response_handler, &state.error_handler);

        return state;
    }

    ModbusRequestState request_raw(Session session, const(char)[] client, const(char)[] slave, ubyte[] message)
    {
        if (message.length < 1 || message.length > 1 + ModbusMessageDataMaxLength)
        {
            session.write_line("One message takes 1 to ", 1 + ModbusMessageDataMaxLength, " bytes, the first being the function code");
            return null;
        }
        ModbusPDU msg = ModbusPDU(cast(FunctionCode)message[0], message[1..$]);
        return sendRequest(session, client, slave, msg);
    }

    ModbusRequestState request_read(Session session, const(char)[] client, const(char)[] slave, const(char)[] reg_type, ushort register, Nullable!ushort count, Nullable!(const(char)[]) data_type)
    {
        RegisterType ty = parseRegisterType(reg_type);
        if (ty == RegisterType.invalid)
        {
            session.write_line("Invalid register type '", reg_type, "'");
            return null;
        }

        immutable ushort n = count ? count.value : 1;
        immutable ushort most = ty < RegisterType.input_register ? 2000 : 125;
        if (n < 1 || n > most)
        {
            session.write_line("One request reads 1 to ", most, " of register type '", reg_type, "'");
            return null;
        }

        ubyte[4] buffer = void;
        ModbusPDU msg = createMessage_Read(buffer, ty, register, n);
        return sendRequest(session, client, slave, msg);
    }

    ModbusRequestState request_write(Session session, const(char)[] client, const(char)[] slave, const(char)[] reg_type, ushort register, Nullable!ushort value, Nullable!(ushort[]) values)
    {
        if (!value && !values)
        {
            session.write_line("No `value` or `values` specified for write request");
            return null;
        }

        RegisterType ty = parseRegisterType(reg_type);
        if (ty != RegisterType.coil && ty != RegisterType.holding_register)
        {
            session.write_line("Invalid register type '", reg_type, "'");
            return null;
        }

        ushort[] data = values ? values.value : (&value.value)[0..1];
        immutable ushort most = ty == RegisterType.coil ? 1968 : 123;
        if (data.length < 1 || data.length > most)
        {
            session.write_line("One request writes 1 to ", most, " of register type '", reg_type, "'");
            return null;
        }

        ubyte[251] buffer = void;
        ModbusPDU msg = createMessage_Write(buffer, ty, register, data);
        return sendRequest(session, client, slave, msg);
    }

    ModbusRequestState request_read_device_id(Session session, const(char)[] client, const(char)[] slave)
    {
        ubyte addr;
        ModbusNode c = lookupClientAndAddress(session, client, slave, addr);
        if (!c)
            return null;

        ModbusRequestState state = alloc!ModbusRequestState(session, slave);

        static immutable ubyte[3] read_id = [ FunctionCode_MEI.read_device_identification, 1, 0 ];
        ModbusPDU msg = ModbusPDU(FunctionCode.mei, read_id[]);
        c.sendRequest(addr, msg, &state.response_handler, &state.error_handler);

        return state;
    }

    ModbusNode lookupClientAndSlave(Session session, const(char)[] client, const(char)[] slave, out ServerMap* map)
    {
        ModbusNode c = Collection!ModbusNode().get(client);
        if (c is null)
        {
            session.write_line("Client '", client, "' doesn't exist");
            return null;
        }

        ModbusProtocolModule* mod = get_module!ModbusProtocolModule();
        map = mod.find_server_by_name(slave);
        if (!map)
        {
            import urt.conv : parse_int;
            size_t taken;
            long result = parse_int(slave, &taken);
            if (taken == slave.length && result >= 1 && result <= 247)
                map = mod.find_server_by_universal_address(cast(ubyte)result);
        }

        return c;
    }

    ModbusNode lookupClientAndAddress(Session session, const(char)[] client, const(char)[] slave, out ubyte addr)
    {
        ServerMap* map;
        ModbusNode c = lookupClientAndSlave(session, client, slave, map);
        if (c)
        {
            if (map)
                addr = map.universal_address;
            else
            {
                import urt.conv : parse_int;
                size_t taken;
                long result = parse_int(slave, &taken);
                if (taken == 0 || taken != slave.length || result < 1 || result > 247)
                {
                    session.write_line("Invalid slave identifier or address '", slave, "'");
                    return null;
                }
                addr = cast(ubyte)result;
            }
        }
        return c;
    }

    RegisterType parseRegisterType(const(char)[] type)
    {
        switch(type)
        {
            case "0":
            case "coil":
                return RegisterType.coil;
            case "1":
            case "discrete":
                return RegisterType.discrete_input;
            case "3":
            case "input":
                return RegisterType.input_register;
            case "4":
            case "holding":
                return RegisterType.holding_register;
            default:
                return RegisterType.invalid;
        }
    }
}


final class ModbusRequestState : CommandState
{
nothrow @nogc:

    ~this() {}

    CommandCompletionState state = CommandCompletionState.in_progress;

    String slave;

    this(Session session, const(char)[] slave)
    {
        super(session, null);
        this.slave = slave.make_string();
    }

    override CommandCompletionState update()
    {
        // TODO: how to handle request cancellation? if we bail, then the client will try and call a dead delegate...

        return state;
    }

    override void request_cancel()
    {
        // TODO: how to handle request cancellation? if we bail, then the client will try and call a dead delegate...
    }

    void response_handler(ref const ModbusPDU request, ref ModbusPDU response, MonoTime request_time, MonoTime response_time)
    {
        if (response.function_code & 0x80)
        {
            import urt.meta.enuminfo : enum_key_from_value;
            if (response.data.length == 0)
                session.write_line("Incomplete response...");
            else
                session.write_line("Exception response from ", slave[], ", code: ", enum_key_from_value!ExceptionCode(response.data[0]));
        }
        else
        {
            session.write_line("Response from ", slave[], " in ", (response_time - request_time).as!"msecs", "ms: ", toHexString(response.data));
            // the raw command sends requests of any shape
            immutable bool known = response.function_code == request.function_code && request.data.length >= 4;
            switch (known ? response.function_code : ubyte(0))
            {
                case FunctionCode.read_coils:
                case FunctionCode.read_discrete_inputs:
                case FunctionCode.read_input_registers:
                case FunctionCode.read_holding_registers:
                    if (response.data.length == 0 || response.data.length <= response.data[0])
                    {
                        session.write_line("Incomplete response...");
                        break;
                    }
                    ubyte byteCount = response.data[0];
                    ushort first = request.data[0..2].bigEndianToNative!ushort;
                    ushort count = request.data[2..4].bigEndianToNative!ushort;
                    switch (response.function_code)
                    {
                        case FunctionCode.read_coils:
                        case FunctionCode.read_discrete_inputs:
                            if (byteCount * 8 < count)
                            {
                                session.write_line("Invalid byte count in response...");
                                break;
                            }
                            for (ushort i = 0; i < count; i++)
                            {
                                bool value = (response.data[1 + i / 8] & (1 << (i % 8))) != 0;
                                session.write_line("  ", first + i, ": ", value ? "ON" : "OFF");
                            }
                            break;
                        case FunctionCode.read_input_registers:
                        case FunctionCode.read_holding_registers:
                            if (byteCount != count * 2)
                            {
                                session.write_line("Invalid byte count in response...");
                                break;
                            }
                            if (count == 2)
                            {
                                uint value = response.data[1 .. 5].bigEndianToNative!uint;
                                session.writef("  {0}: {1, 04x}_{2, 04x} (i: {3}, f: {4})\n", first, value >> 16, value & 0xFFFF, int(value), *cast(float*)&value);
                            }
                            else
                            {
                                for (ushort i = 0; i < count; i++)
                                {
                                    uint offset = 1 + i*2;
                                    ushort value = response.data[offset .. offset + 2][0..2].bigEndianToNative!ushort;
                                    session.writef("  {0}: {1, 04x} ({2})\n", first + i, value, value);
                                }
                            }
                            break;
                        default:
                            assert(0); // unreachable
                    }
                    break;
                case FunctionCode.write_single_coil:
                case FunctionCode.write_single_register:
                    if (response.data.length < 4)
                    {
                        session.write_line("Incomplete response...");
                        break;
                    }
                    ushort reg = request.data[0..2].bigEndianToNative!ushort;
                    ushort value = request.data[2..4].bigEndianToNative!ushort;
                    session.writef("  {0}: {1, 04x} ({2})\n", reg, value, value);
                    break;
                case FunctionCode.write_multiple_coils:
                case FunctionCode.write_multiple_registers:
                    if (response.data.length < 4)
                    {
                        session.write_line("Incomplete response...");
                        break;
                    }
                    ushort start = response.data[0..2].bigEndianToNative!ushort;
                    ushort written = response.data[2..4].bigEndianToNative!ushort;
                    session.writef("  {0}: {1} written
", start, written);
                    break;
                default:
                    break;
            }
        }
        state = CommandCompletionState.finished;
    }

    void error_handler(ModbusErrorType errorType, ref const ModbusPDU request, MonoTime request_time)
    {
        Duration reqDuration = getTime() - request_time;
        if (errorType == ModbusErrorType.Timeout)
        {
            session.write_line("Timeout waiting for response from ", slave[], " after ", reqDuration.as!"msecs", "ms");
            state = CommandCompletionState.timeout;
        }
        else
            state = CommandCompletionState.error;
    }
}

unittest
{
    import manager.console.console : Console;
    import manager.console.session : StringSession;

    Console* console = alloc!Console(null, StringLit!"test.modbus-request");
    scope(exit) free(console);
    StringSession session = console.createSession!StringSession();
    scope(exit)
    {
        console.destroy_session(session);
        Collection!Session().update_all();
    }
    ModbusRequestModule* mb = &ModbusRequestModule.module_state;

    // a count in range gets as far as looking for the client
    bool in_range()
    {
        scope(exit) session.clearOutput();
        return session.getOutput() == "Client 'none' doesn't exist\n";
    }
    static struct Limit
    {
        string type;
        ushort most;
    }
    static immutable Limit[4] reads = [Limit("coil", 2000), Limit("discrete", 2000), Limit("input", 125), Limit("holding", 125)];
    foreach (ref l; reads)
    {
        foreach (count; [0, 1, l.most, l.most + 1])
        {
            assert(!mb.request_read(session, "none", "1", l.type, 0, Nullable!ushort(cast(ushort)count), Nullable!(const(char)[])()));
            assert(in_range() == (count >= 1 && count <= l.most));
        }
    }
    static immutable Limit[4] writes = [Limit("holding", 123), Limit("coil", 1968), Limit("discrete", 0), Limit("input", 0)];
    ushort[1969] values;
    foreach (ref l; writes)
    {
        foreach (count; [0, 1, l.most, l.most + 1])
        {
            assert(!mb.request_write(session, "none", "1", l.type, 0, Nullable!ushort(), Nullable!(ushort[])(values[0 .. count])));
            assert(in_range() == (count >= 1 && count <= l.most));
        }
    }
    ubyte[254] message;
    foreach (count; [0, 1, 253, 254])
    {
        assert(!mb.request_raw(session, "none", "1", message[0 .. count]));
        assert(in_range() == (count == 1 || count == 253));
    }
}

unittest
{
    import manager.console.console : Console;
    import manager.console.session : StringSession;

    Console* console = alloc!Console(null, StringLit!"test.modbus-reply");
    scope(exit) free(console);
    StringSession session = console.createSession!StringSession();
    scope(exit)
    {
        console.destroy_session(session);
        Collection!Session().update_all();
    }

    void answer(ref ModbusPDU request, ubyte code, const(ubyte)[] data)
    {
        ModbusRequestState state = alloc!ModbusRequestState(session, "1");
        scope(exit) free(state);
        ModbusPDU response = ModbusPDU(cast(FunctionCode)code, data);
        session.clearOutput();
        state.response_handler(request, response, MonoTime(), MonoTime());
        assert(state.update() == CommandCompletionState.finished);
    }
    bool prints(const(char)[] text)
        => session.getOutput()[].contains(text);

    // a device's reply may hold less than it claims, or nothing
    static struct Case
    {
        ubyte code;
        immutable(ubyte)[] reply;
        string complete;
    }
    static immutable Case[5] cases = [Case(FunctionCode.read_coils, [4, 0, 1, 0, 2], "  25: ON"),
                                      Case(FunctionCode.read_holding_registers, [4, 0, 1, 0, 2], "0001_0002"),
                                      Case(FunctionCode.write_single_register, [0, 0, 0, 32], "  0: 0020"),
                                      Case(FunctionCode.write_multiple_registers, [0, 0, 0, 32], "32 written"),
                                      Case(0x83, [2], "code: illegal_data_address")];
    foreach (ref c; cases)
    {
        ubyte[4] fields = [0, 0, 0, c.code == FunctionCode.read_holding_registers ? 2 : 32];
        ModbusPDU request = ModbusPDU(cast(FunctionCode)(c.code & 0x7F), fields[]);
        foreach (n; 0 .. c.reply.length)
        {
            answer(request, c.code, c.reply[0 .. n]);
            assert(prints("Incomplete response"));
        }
        answer(request, c.code, c.reply);
        assert(prints(c.complete) && !prints("Incomplete"));

        // a raw request too short to describe the reply, and a reply to another function, are only shown
        if (c.code & 0x80)
            continue;
        foreach (n; 0 .. 4)
        {
            request = ModbusPDU(cast(FunctionCode)c.code, fields[0 .. n]);
            answer(request, c.code, c.reply);
            assert(prints("Response from 1") && !prints(c.complete));
        }
        request = ModbusPDU(FunctionCode.diagnostics, fields[]);
        answer(request, c.code, c.reply);
        assert(prints("Response from 1") && !prints(c.complete));
    }
}
