module protocol.modbus.message;

version (modbus_iface):

import urt.endian;


enum ModbusMessageDataMaxLength = 252;

enum RegisterType : ubyte
{
    invalid = cast(ubyte)-1,
    coil = 0,
    discrete_input = 1,
    input_register = 3,
    holding_register = 4
}

enum FunctionCode : ubyte
{
    read_coils = 0x01,                        // Read the status of coils in a slave device
    read_discrete_inputs = 0x02,              // Read the status of discrete inputs in a slave
    read_holding_registers = 0x03,            // Read the contents of holding registers in the slave
    read_input_registers = 0x04,              // Read the contents of input registers in the slave
    write_single_coil = 0x05,                 // Write a single coil in the slave
    write_single_register = 0x06,             // Write a single holding register in the slave
    read_exception_status = 0x07,             // Read the contents of eight Exception Status outputs in a slave
    diagnostics = 0x08,                       // Various sub-functions for diagnostics and testing
    program_484 = 0x09,                       // EXOTIC: Program the 484
    poll_484 = 0x0A,                          // EXOTIC: Poll the 484
    get_com_event_counter = 0x0B,             // Get the status of the communication event counter in the slave
    get_com_event_log = 0x0C,                 // Retrieve the slave's communication event log
    program_controller = 0x0D,                // EXOTIC: Program the controller
    poll_controller = 0x0E,                   // EXOTIC: Poll the controller
    write_multiple_coils = 0x0F,              // Write multiple coils in a slave device
    write_multiple_registers = 0x10,          // Write multiple registers in a slave device
    report_server_id = 0x11,                  // Request the unique identifier of a slave
    program_884_m84 = 0x12,                   // EXOTIC: Program the 884 or M84
    reset_comm_link = 0x13,                   // EXOTIC: Reset the communication link
    read_file_record = 0x14,                  // Read the contents of a file record in the slave
    write_file_record = 0x15,                 // Write to a file record in the slave
    mask_write_register = 0x16,               // Modify the contents of a register using a combination of AND and OR
    read_and_write_multiple_registers = 0x17, // Read and write multiple registers in a single transaction
    read_fifo_queue = 0x18,                   // Read from a FIFO queue of registers in the slave
    mei = 0x2B                                // MODBUS Encapsulated Interface (MEI) Transport
}

enum FunctionCode_Diagnostic : ushort
{
    return_query_data = 0x00,                       // Return Query Data
    restart_communications_option = 0x01,           // Restart Communications Option
    return_diagnostic_register = 0x02,              // Return Diagnostic Register
    change_ascii_input_delimiter = 0x03,            // Change ASCII Input Delimiter
    force_listen_only_mode = 0x04,                  // Force Listen Only Mode
    clear_counters_and_diagnostic_register = 0x0A,  // Clear Counters and Diagnostic Register
    return_bus_message_count = 0x0B,                // Return Bus Message Count
    return_bus_communication_error_count = 0x0C,    // Return Bus Communication Error Count
    return_bus_exception_error_count = 0x0D,        // Return Bus Exception Error Count
    return_slave_message_count = 0x0E,              // Return Slave Message Count
    return_slave_no_response_count = 0x0F,          // Return Slave No Response Count
    return_slave_nak_count = 0x10,                  // Return Slave NAK Count
    return_slave_busy_count = 0x11,                 // Return Slave Busy Count
    return_bus_character_overrun_count = 0x12,      // Return Bus Character Overrun Count
    clear_overrun_counter_and_flag = 0x14,          // Clear Overrun Counter and Flag
}

enum FunctionCode_MEI : ubyte
{
    can_open_general_reference_request_and_response_pdu = 0x0D,
    read_device_identification = 0x0E,
}

enum ExceptionCode : ubyte
{
    none = 0,
    illegal_function = 0x01,            // The function code received in the query is not an allowable action for the slave
    illegal_data_address = 0x02,        // The data address received in the query is not an allowable address for the slave
    illegal_data_value = 0x03,          // A value contained in the query data field is not an allowable value for the slave
    slave_device_failure = 0x04,        // An unrecoverable error occurred while the slave was attempting to perform the requested action
    acknowledge = 0x05,                 // The slave has accepted the request and is processing it, but a long duration of time is required
    slave_device_busy = 0x06,           // The slave is engaged in processing a long–duration command. The master should retry later
    negative_acknowledge = 0x07,        // The slave cannot perform the program function received in the query
    memory_parity_error = 0x08,         // The slave detected a parity error in memory. The master can retry the request, but service may be required on the slave device
    undefined = 0x09,
    gateway_path_unavailable = 0x0A,    // Specialized for Modbus gateways. Indicates a misconfigured gateway
    gateway_target_device_failed_to_respond = 0x0B, // Specialized for Modbus gateways. Sent when slave fails to respond
}


struct ModbusPDU
{
    FunctionCode function_code;
    const(ubyte)[] data;
}


ModbusPDU createMessage_Read(return ref ubyte[4] data, RegisterType type, ushort register, ushort count = 1) nothrow @nogc
{
    static immutable ubyte[5] code_for_reg_type = [ 1, 2, 0, 4, 3 ];
    data[0 .. 2] = register.nativeToBigEndian;
    data[2 .. 4] = count.nativeToBigEndian;
    return ModbusPDU(cast(FunctionCode)code_for_reg_type[type], data[]);
}

ModbusPDU createMessage_Write(return ref ubyte[251] data, RegisterType type, ushort register, const(ushort)[] values) nothrow @nogc
{
    const bool coil = type == RegisterType.coil;
    assert(coil || type == RegisterType.holding_register);
    assert(values.length <= (coil ? 1968 : 123), "too many values for one modbus write");
    data[0 .. 2] = register.nativeToBigEndian;
    if (values.length == 1)
    {
        data[2 .. 4] = nativeToBigEndian(cast(ushort)(coil ? (values[0] ? 0xFF00 : 0) : values[0]));
        return ModbusPDU(coil ? FunctionCode.write_single_coil : FunctionCode.write_single_register, data[0 .. 4]);
    }
    data[2 .. 4] = nativeToBigEndian(cast(ushort)values.length);
    data[4] = cast(ubyte)(coil ? (values.length + 7) / 8 : values.length * 2);
    data[5 .. $] = 0;
    foreach (i, v; values)
    {
        if (coil)
            data[5 + i / 8] |= (v ? 1 : 0) << (i % 8);
        else
            data[5 + i * 2 .. 7 + i * 2][0 .. 2] = v.nativeToBigEndian;
    }
    return ModbusPDU(coil ? FunctionCode.write_multiple_coils : FunctionCode.write_multiple_registers, data[0 .. 5 + data[4]]);
}


unittest
{
    ushort[1968] coils = 1;
    foreach (count; [2, 8, 9, 248, 249, 256, 257, 1968])
    {
        ubyte[251] buffer = void;
        ModbusPDU pdu = createMessage_Write(buffer, RegisterType.coil, 0, coils[0 .. count]);
        assert(pdu.data.length == 5 + (count + 7) / 8 && pdu.data[4] == (count + 7) / 8);
        assert(pdu.data[$ - 1] == 0xFF >> (7 - (count - 1) % 8));
    }
}
