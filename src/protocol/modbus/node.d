module protocol.modbus.node;

version (modbus_node):

import urt.array;
import urt.lifetime;
import urt.log;
import urt.string;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.plugin;

import protocol.modbus;
import protocol.modbus.iface : ModbusFrame, ModbusFrameType, modbus_frame_headroom;
import protocol.modbus.message;

import router.iface;
import router.iface.packet : PacketType, PCP;

nothrow @nogc:


enum ModbusErrorType
{
    Timeout,
    Failed,
}

alias ModbusRequestHandler = void delegate(ubyte client_address, ushort sequence_number, ref const ModbusPDU request, MonoTime request_time) nothrow @nogc;
alias ModbusResponseHandler = void delegate(ref const ModbusPDU request, ref ModbusPDU response, MonoTime request_time, MonoTime response_time) nothrow @nogc;
alias ModbusErrorHandler = void delegate(ModbusErrorType errorType, ref const ModbusPDU request, MonoTime request_time) nothrow @nogc;
alias ModbusSnoopHandler = void delegate(ubyte server_address, ref const ModbusPDU request, ref ModbusPDU response, MonoTime request_time, MonoTime response_time) nothrow @nogc;

struct ModbusNodeModule
{
    mixin DeclareStaticModule!"protocol.mb.node";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_collection!ModbusNode();
    }

    static void update()
    {
        Collection!ModbusNode().update_all();
    }
}

final class ModbusNode : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("interface", iface),
                                 Prop!("address", address),
                                 SnoopProperty);
nothrow @nogc:

    ~this() {}

    enum type_name = "mb-node";
    enum path = "/protocol/modbus/node";
    enum collection_id = CollectionType.mb_node;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!ModbusNode, id, flags);
    }

    // Properties

    inout(BaseInterface) iface() inout pure
        => _iface;
    void iface(BaseInterface value)
    {
        if (_iface is value)
            return;
        if (_subscribed)
        {
            _iface.unsubscribe(&incoming_packet);
            _iface.unsubscribe(&iface_state_change);
            _subscribed = false;
        }
        _iface = value;
        mark_set!(typeof(this), "interface")();
        restart();
    }

    ubyte address() const pure
        => _requested_address != 0 ? _requested_address : _address;
    void address(ubyte value)
    {
        if (_requested_address == value)
            return;
        _requested_address = value;
        mark_set!(typeof(this), "address")();
        restart();
    }

    version (modbus_snoop)
    {
        alias SnoopProperty = AliasSeq!(Prop!("snoop", snoop));

        bool snoop() const pure
            => _snooping;
        void snoop(bool value)
        {
            if (_snooping == value)
                return;
            _snooping = value;
            mark_set!(typeof(this), "snoop")();
            restart();
        }
    }
    else
        alias SnoopProperty = AliasSeq!();

    // API

    ModbusRequestHandler requestHandler;
    ModbusSnoopHandler snoop_handler;

    void setRequestHandler(ModbusRequestHandler handler) pure nothrow @nogc
    {
        requestHandler = handler;
    }

    void setSnoopHandler(ModbusSnoopHandler handler)
    {
        snoop_handler = handler;
    }

    bool isSnooping() const
        => _snooping;

    bool sendRequest(ubyte server_address, ref const ModbusPDU request, ModbusResponseHandler response_handler, ModbusErrorHandler error_handler = null, ushort timeout = 500, PCP pcp = PCP.be, bool dei = false) nothrow @nogc
    {
        if (_snooping)
        {
            log.warning("can't send requests while snooping bus: ", _iface.name[]);
            return false;
        }

        MonoTime now = getTime();
        ushort seq = ++_sequence_number;
        int tag = send_packet(server_address, seq, request, ModbusFrameType.request, pcp, dei);
        if (tag < 0)
        {
            // queue rejected immediately - notify caller
            if (error_handler)
                error_handler(ModbusErrorType.Failed, request, now);
            return false;
        }

        PendingRequest* req = &_pending.pushBack();
        req.request_time = now;
        req.set_request(request);
        req.sequence_number = seq;
        req.timeout = timeout;
        req.server_address = server_address;
        req.response_handler = response_handler;
        req.error_handler = error_handler;
        req.tag = cast(ubyte)tag;
        return true;
    }

    void sendResponse(ubyte client_address, ushort sequence_number, ref const ModbusPDU response) nothrow @nogc
    {
        send_packet(client_address, sequence_number, response, ModbusFrameType.response);
    }

protected:

    override bool validate() const pure
        => _iface !is null;

    override CompletionStatus startup()
    {
        if (!_iface)
            restart();
        if (!_iface.running)
            return CompletionStatus.continue_;

        if (_address == 0)
        {
            auto mod = get_module!ModbusProtocolModule();
            if (_requested_address != 0)
            {
                if (!mod.try_claim_universal_address(_requested_address))
                {
                    log.warning("universal address ", _requested_address, " already in use");
                    return CompletionStatus.error;
                }
                _address = _requested_address;
            }
            else
                _address = mod.allocate_universal_address(0, true);
        }

        if (_snooping)
            _pending.pushBack(); // temp storage for snooped requests

        _iface.subscribe(&incoming_packet, PacketFilter(type: PacketType.modbus));
        _iface.subscribe(&iface_state_change);
        _subscribed = true;

        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_subscribed)
        {
            _iface.unsubscribe(&incoming_packet);
            _iface.unsubscribe(&iface_state_change);
            _subscribed = false;
        }

        if (_address != 0)
        {
            get_module!ModbusProtocolModule().release_universal_address(_address);
            _address = 0;
        }

        while (_pending.length)
            fail_request(0, ModbusErrorType.Failed);

        return CompletionStatus.complete;
    }

    override void update()
    {
        if (_snooping)
            return;

        MonoTime now = getTime();
        for (size_t i = 0; i < _pending.length;)
        {
            if (now - _pending[i].request_time > msecs(_pending[i].timeout * 2))
                fail_request(i, ModbusErrorType.Timeout);
            else
                ++i;
        }
    }

private:

    struct PendingRequest
    {
        MonoTime request_time;
        FunctionCode function_code;
        ubyte request_length;
        ubyte[4] request_head; // address and count: all a handler needs to place the reply
        ushort sequence_number;
        ushort timeout;
        ubyte server_address;
        ModbusResponseHandler response_handler;
        ModbusErrorHandler error_handler;
        ubyte tag;

        void set_request(ref const ModbusPDU r) nothrow @nogc
        {
            function_code = r.function_code;
            request_length = r.data.length < 4 ? cast(ubyte)r.data.length : 4;
            request_head[0 .. request_length] = r.data[0 .. request_length];
        }
        ModbusPDU request() const return nothrow @nogc
            => ModbusPDU(function_code, request_head[0 .. request_length]);
    }

    ObjectRef!BaseInterface _iface;
    version (modbus_snoop)
        bool _snooping;
    else
        enum _snooping = false;
    bool _subscribed;
    ubyte _address;
    ubyte _requested_address;
    ushort _sequence_number = 0;
    Array!PendingRequest _pending;

    void iface_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
    }

    void incoming_packet(const(Packet)* p, BaseInterface iface, PacketDirection dir, void* user_data) nothrow @nogc
    {
        auto pdu = cast(const(ubyte)[])p.data;
        if (pdu.length < 1)
            return;

        ref const ModbusFrame hdr = p.hdr!ModbusFrame();

        if (hdr.type == ModbusFrameType.request && hdr.dst_address == _address)
        {
            if (!requestHandler)
                return;

            ModbusPDU request = ModbusPDU(cast(FunctionCode)pdu[0], pdu[1 .. $]);
            requestHandler(hdr.src_address, hdr.sequence_number, request, p.creation_time);
        }
        else if (!_snooping)
        {
            foreach (i, ref PendingRequest req; _pending)
            {
                if (hdr.src_address != req.server_address)
                    continue;
                if (hdr.sequence_number != req.sequence_number)
                    continue;

                PendingRequest done = req;
                _pending.remove(i);
                const request = done.request;
                ModbusPDU response = ModbusPDU(cast(FunctionCode)pdu[0], pdu[1 .. $]);
                done.response_handler(request, response, done.request_time, p.creation_time);
                return;
            }
        }
        else if (snoop_handler)
        {
            // if the sequence number changes, it must be a new transaction
            if (_pending[0].sequence_number != hdr.sequence_number)
            {
                if (hdr.type != ModbusFrameType.request)
                    return;

                _pending[0].request_time = p.creation_time;
                const request = ModbusPDU(cast(FunctionCode)pdu[0], pdu[1 .. $]);
                _pending[0].set_request(request);
                _pending[0].sequence_number = hdr.sequence_number;
                _pending[0].server_address = hdr.dst_address;
            }
            else
            {
                if (hdr.type != ModbusFrameType.response || _pending[0].request_time == MonoTime())
                    return;

                ModbusPDU response = ModbusPDU(cast(FunctionCode)pdu[0], pdu[1 .. $]);
                const request = _pending[0].request;
                snoop_handler(hdr.src_address, request, response, _pending[0].request_time, p.creation_time);
            }
        }
    }

    void send_status(int msg_handle, MessageState state) nothrow @nogc
    {
        if (msg_handle < 0)
            return;

        // only act on failure states; successful delivery is handled by incoming_packet
        if (state < MessageState.failed)
            return;

        foreach (i, ref PendingRequest req; _pending)
        {
            if (req.tag != cast(ubyte)msg_handle)
                continue;
            fail_request(i, ModbusErrorType.Failed);
            break;
        }
    }

    void fail_request(size_t i, ModbusErrorType error)
    {
        PendingRequest req = _pending[i];
        _pending.remove(i);
        if (error == ModbusErrorType.Timeout && req.tag)
            _iface.abort(req.tag);
        if (req.error_handler)
        {
            const request = req.request;
            req.error_handler(error, request, req.request_time);
        }
    }

    int send_packet(ubyte dst_address, ushort sequence_number, ref const ModbusPDU message, ModbusFrameType type, PCP pcp = PCP.be, bool dei = false) nothrow @nogc
    {
        Packet* p = alloc_packet!ModbusFrame(1 + message.data.length, modbus_frame_headroom);
        if (!p)
            return -1;
        ubyte[] buffer = cast(ubyte[])p.payload;
        buffer[0] = message.function_code;
        buffer[1 .. $] = message.data[];

        ref ModbusFrame hdr = p.hdr!ModbusFrame();
        hdr.sequence_number = sequence_number;
        hdr.type = type;
        hdr.function_code = message.function_code;
        hdr.src_address = _address;
        hdr.dst_address = dst_address;
        p.pcp = pcp;
        p.dei = dei;

        MessageCallback cb = type == ModbusFrameType.request ? &send_status : null;
        return _iface.forward(p, cb);
    }
}

unittest
{
    // an interface that takes every request and never answers
    static final class SilentInterface : BaseInterface
    {
        enum type_name = "modbus-silent-interface";
    nothrow @nogc:

        uint sent;
        uint aborted;

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!SilentInterface, id, flags);
        }
        void start()
        {
            set_state(State.running);
        }
        override CompletionStatus startup()
            => CompletionStatus.complete;
        override int transmit(Packet* packet, MessageCallback, const(QueuePolicy)*)
        {
            packet_free(packet);
            return ++sent;
        }
        override void abort(int, MessageState)
        {
            ++aborted;
        }
    }

    static struct Outcome
    {
        uint[2] errors;
        ushort last_register;
    nothrow @nogc:
        void response(ref const ModbusPDU, ref ModbusPDU, MonoTime, MonoTime)
        {
            assert(false);
        }
        void error(ModbusErrorType type, ref const ModbusPDU request, MonoTime)
        {
            ++errors[type];
            last_register = request.data[1];
        }
    }

    SilentInterface wire = Collection!SilentInterface().alloc("modbus-silent-wire");
    Collection!SilentInterface().add(wire);
    wire.start();
    ModbusNode node = Collection!ModbusNode().create("modbus-silent-node");
    node.iface = wire;
    foreach (i; 0 .. 5)
        Collection!ModbusNode().update_all();
    assert(node.running);

    Outcome outcome;
    void send(ubyte register, ushort timeout)
    {
        ubyte[4] data = [0, register, 0, 1];
        ModbusPDU request = ModbusPDU(FunctionCode.read_holding_registers, data[]);
        assert(node.sendRequest(1, request, &outcome.response, &outcome.error, timeout));
    }

    // only the request whose time is up is given up
    send(7, 60_000);
    send(8, 1);
    MonoTime start = getTime();
    while (getTime() - start <= 1.msecs)
        node.update();
    assert(outcome.errors == [0, 0]);
    while (getTime() - start <= 3.msecs) {}
    node.update();
    assert(wire.sent == 2 && wire.aborted == 1);
    assert(outcome.errors == [1, 0] && outcome.last_register == 8);

    // the rest fail with the node
    node.destroy();
    Collection!ModbusNode().update_all();
    assert(outcome.errors == [1, 1] && outcome.last_register == 7);
    wire.destroy();
    Collection!BaseInterface().update_all();
}
