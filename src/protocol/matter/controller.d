module protocol.matter.controller;

version (matter):

import urt.array;
import urt.crypto.p256 : P256Point;
import urt.crypto.random;
import urt.inet;
import urt.lifetime : forward, move;
import urt.mem;
import urt.meta : AliasSeq;
import urt.string;
import urt.time;

import manager : g_app;
import manager.base;
import manager.collection;
import manager.secret : Secret, secure_zero;

import protocol.matter.case_;
import protocol.matter.channel;
import protocol.matter.fabric;
import protocol.matter.im;
import protocol.matter.onboarding;
import protocol.matter.pase;
import protocol.matter.tlv;

import router.iface.endpoint : UDPEndpoint, UDPReceiveInfo, udp_open;

nothrow @nogc:


// Owns a fabric, and the UDP port its nodes are reached through.
final class MatterController : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("secret", secret));
nothrow @nogc:

    enum type_name = "matter";
    enum path = "/protocol/matter/controller";
    enum collection_id = CollectionType.matter_controller;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!MatterController, id, flags);
    }

    ~this() {}

    // Properties...

    // The password of this secret makes the fabric: the same one gives the same fabric, with the same devices on it.
    final inout(Secret) secret() inout pure
        => _secret.get;
    final void secret(Secret value)
    {
        if (_secret.get is value)
            return;
        _secret = value;
        mark_set!(typeof(this), "secret")();
        restart();
    }

protected:

    override bool validate() const pure
        => _secret.get !is null && _secret.get.plaintext.length >= min_secret;

    override const(char)[] status_detail() const pure
    {
        const s = _secret.get;
        return _state == State.validate && s && s.plaintext.length < min_secret ? "The secret needs a plain-text password of 16 characters or more" : null;
    }

    override CompletionStatus startup()
    {
        InetAddress local = InetAddress(IPv6Addr.any, matter_port);
        _endpoint = udp_open(&local, null, &receive);
        if (!_endpoint)
        {
            _fail_reason = "Cannot open UDP port 5540";
            return CompletionStatus.error;
        }
        _fabric.derive(_secret.get.plaintext);
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_endpoint)
        {
            _endpoint.close();
            _endpoint = null;
        }
        _fabric = Fabric.init;
        return CompletionStatus.complete;
    }

package:

    ref const(Fabric) fabric() const pure
        => _fabric;

    // An identifier that none of the nodes has, as the packets for a session are told by it alone.
    ushort new_session()
    {
        bool taken;
        do
        {
            taken = ++_session == 0;
            foreach (node; Collection!MatterNode().values)
                taken |= node._controller.get is this && node._local_session == _session;
        }
        while (taken);
        return _session;
    }

    bool send(ref const InetAddress peer, const(ubyte)[] packet)
        => _endpoint && _endpoint.sendto(packet, peer) == packet.length;

private:
    enum min_secret = 16;

    ObjectRef!Secret _secret;
    UDPEndpoint* _endpoint;
    Fabric _fabric;
    ushort _session;

    void receive(UDPEndpoint*, const(void)[] data, ref UDPReceiveInfo info)
    {
        const packet = cast(const(ubyte)[])data;
        if (packet.length > max_packet || !valid_packet(packet))
            return;
        foreach (node; Collection!MatterNode().values)
        {
            if (node._controller.get is this && node._channel.matches(packet))
            {
                ubyte[max_packet] buffer = void;
                buffer[0 .. packet.length] = packet[];
                node.receive(buffer[0 .. packet.length], info.source);
                return;
            }
        }
    }
}


// Delivers each message that answers the request for `path`: a report, the response to the request's opcode, or a status.
// The last has `done` set, and is null when the node gave no such answer.
alias ReplyHandler = void delegate(ref const Path path, const(Message)* message, bool done) nothrow @nogc;

// A device on the fabric. One with a setup code and no node identifier is added to the fabric first.
final class MatterNode : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("controller", controller),
                                 Prop!("address", address),
                                 Prop!("code", code),
                                 Prop!("node-id", node_id),
                                 Elem!("last-failure", String, ReadOnly));
nothrow @nogc:

    enum type_name = "matter-node";
    enum path = "/protocol/matter/node";
    enum collection_id = CollectionType.matter_node;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!MatterNode, id, flags);
        _channel.on_send = &send_packet;
        _channel.on_message = &on_message;
    }

    ~this() {}

    // Properties...

    final inout(MatterController) controller() inout pure
        => _controller.get;
    final void controller(MatterController value)
    {
        if (_controller.get is value)
            return;
        _controller = value;
        mark_set!(typeof(this), "controller")();
        restart();
    }

    final InetAddress address() const pure
        => _address;
    final const(char)[] address(InetAddress value)
    {
        auto ip = value.as_ipv6;
        if (!ip)
            return "Matter needs an IPv6 address";
        if (!ip.port)
            ip.port = matter_port;
        if (value == _address)
            return null;
        _address = value;
        _code_refused = false;
        mark_set!(typeof(this), "address")();
        set_last_failure(null);
        restart();
        return null;
    }

    final ref const(String) code() const pure
        => _code;
    final const(char)[] code(String value)
    {
        SetupCode parsed;
        if (value && !parse_setup_code(value[], parsed))
            return "Not a Matter setup code (put it in quotes)";
        _passcode = parsed.passcode;
        _code = value.move;
        _code_refused = false;
        mark_set!(typeof(this), "code")();
        set_last_failure(null);
        if (!_node_id)
            restart();
        return null;
    }

    final ulong node_id() const pure
        => _node_id;
    final void node_id(ulong value)
    {
        if (value == _node_id)
            return;
        _node_id = value;
        mark_set!(typeof(this), "node-id")();
        restart();
    }

    // API...

    // Queues a request for `path`, whose payload is written by one of the functions in im.d.
    void request(IMOpcode opcode, ref const Path path, const(ubyte)[] payload, ReplyHandler handler)
    {
        assert(running, "the node is not connected");
        _requests ~= Request(opcode, path, Array!ubyte(payload), handler);
        send_next();
    }

    // The request still completes, but nobody hears of it.
    void forget(ReplyHandler handler)
    {
        foreach (ref r; _requests[])
        {
            if (r.handler is handler)
                r.handler = null;
        }
    }

protected:

    override bool validate() const pure
        => _controller.get !is null && _address.family == AddressFamily.ipv6 && (_node_id || (_passcode && !_code_refused));

    override const(char)[] status_detail() const pure
    {
        if (_state == State.validate && _code_refused && !_node_id)
            return "The device refused the setup code";
        if (_state != State.starting)
            return null;
        final switch (_step)
        {
            case Step.idle:
            case Step.ready:
                return null;
            case Step.parameters, Step.hashing, Step.pake, Step.proof, Step.arm, Step.signing_request, Step.root, Step.certificate:
                return "Pairing";
            case Step.sigma1, Step.sigma3, Step.complete:
                return "Connecting";
            case Step.failed:
                return _fail_reason;
        }
    }

    override CompletionStatus startup()
    {
        if (_step == Step.idle)
        {
            if (!_controller.get || !_controller.get.running)
                return CompletionStatus.continue_;
            _channel.peer = _address;
            _fabric = _controller.get.fabric.id;
            if (_node_id)
                connect();
            else
                pair();
            arm_timer();
        }
        if (_step == Step.failed || !has_fabric)
            return CompletionStatus.error;
        return _step == Step.ready ? CompletionStatus.complete : CompletionStatus.continue_;
    }

    override CompletionStatus shutdown()
    {
        g_app.cancel(&on_timer);
        _channel.close();
        release();
        _step = Step.idle;
        while (_requests.length)
            finish_request(null);
        return CompletionStatus.complete;
    }

    override void update()
    {
        if (!has_fabric)
            restart();
    }

package:

    void receive(ubyte[] packet, ref const InetAddress source)
    {
        _channel.receive(packet, source, getTime());
        send_next();
        arm_timer();
    }

private:
    enum Step : ubyte
    {
        idle,
        parameters, hashing, pake, proof,                   // PASE
        arm, signing_request, root, certificate, complete,  // joining the fabric
        sigma1, sigma3,                                     // CASE
        ready,
        failed,
    }

    // What the steps from `arm` on invoke, and the command that answers it. It is the same one for a plain status.
    struct Joining
    {
        ubyte cluster, command, response;
    }
    static immutable Joining[5] joining = [
        Joining(0x30, 0x00, 0x01), Joining(0x3E, 0x04, 0x05), Joining(0x3E, 0x0B, 0x0B), Joining(0x3E, 0x06, 0x08), Joining(0x30, 0x04, 0x05),
    ];

    enum fail_safe_seconds = 60;
    enum ushort test_vendor = 0xFFF1;

    struct Request
    {
        IMOpcode opcode;
        Path path;
        Array!ubyte payload;
        ReplyHandler handler;
    }

    ObjectRef!MatterController _controller;
    InetAddress _address;
    String _code;
    uint _passcode;
    bool _code_refused;
    Step _step;
    ushort _local_session;
    ulong _fabric;
    ulong _node_id;
    ulong _new_node_id;     // while the device is joining
    P256Point _key;         // the device's, while it is joining
    Pase* _pase;
    Case* _case;
    Array!Request _requests;
    Channel _channel;

    void pair()
    {
        // the console reads numbers as doubles, which hold an identifier exactly when its low half is zero
        ubyte[8] random = 0;
        if (!prepare(_pase))
            return;
        if (!crypto_random_bytes(random[0 .. 4]))
            return fail("No random numbers");
        _new_node_id = .node_id(random);
        send(Step.parameters, Protocol.secure_channel, SecureOpcode.pbkdf_request, _pase.request(_local_session, _channel.payload));
    }

    void connect()
    {
        if (!prepare(_case))
            return;
        send(Step.sigma1, Protocol.secure_channel, SecureOpcode.sigma1,
             _case.sigma1(_controller.get.fabric, peer_id, _local_session, _channel.payload));
    }

    bool prepare(T)(ref T* handshake)
    {
        handshake = allocate!T();
        if (!handshake || !_channel.reserve())
            fail("Out of memory");
        else if (!_channel.open())
            fail("No random numbers");
        else
        {
            _local_session = _controller.get.new_session();
            return true;
        }
        return false;
    }

    // Whether the controller is still on the fabric that we started with. Another secret makes it another fabric.
    bool has_fabric() const pure
        => _controller.get && _controller.get.running && _controller.get.fabric.id == _fabric;

    ulong peer_id() const pure
        => _node_id ? _node_id : _new_node_id;

    void release()
    {
        wipe(_pase);
        wipe(_case);
    }

    bool send_packet(ref const InetAddress peer, const(ubyte)[] packet)
    {
        auto c = _controller.get;
        return c && c.send(peer, packet);
    }

    void send(Step step, Protocol protocol, ubyte opcode, size_t length)
    {
        if (!length)
            return fail("The device gave an answer we cannot use");
        enter(step);
        _channel.send(protocol, opcode, length, getTime());
    }

    static Path joining_path(Step step) pure
        => Path(0, joining[step - Step.arm].cluster, joining[step - Step.arm].command);

    void invoke(Step step, ref TLVWriter fields)
    {
        assert(!fields.failed);
        const Path path = joining_path(step);
        send(step, Protocol.interaction, IMOpcode.invoke, write_invoke(_channel.payload, path, fields.buffer[0 .. fields.length]));
    }

    void enter(Step step)
    {
        _step = step;
        if (step == Step.ready)
            set_last_failure(null);
        write_status();
    }

    void set_last_failure(const(char)[] reason)
    {
        prop_element(prop_index!(typeof(this), "last-failure")).try_write(reason);
    }

    void fail(const(char)[] reason)
    {
        _fail_reason = reason;
        set_last_failure(reason);
        _channel.close();
        enter(Step.failed);
        if (_state == State.running)
            restart_deferred();
    }

    void on_message(ref Message message)
    {
        if (message.unsolicited)
        {
            if (message.protocol == Protocol.secure_channel && message.opcode == SecureOpcode.status)
                fail("The device closed the session");
        }
        else if (_step == Step.ready)
            on_reply(message);
        else if (message.protocol == Protocol.secure_channel)
            on_handshake(message);
        else
            on_joining(message);
    }

    void on_handshake(ref Message message)
    {
        ubyte[] output = _channel.payload;
        if (message.opcode == SecureOpcode.status)
        {
            // general code, protocol and protocol code, all 0 for success
            static immutable ubyte[8] success;
            if (message.payload.length < 8 || message.payload[0 .. 8] != success || (_step != Step.proof && _step != Step.sigma3))
                return fail(_step == Step.sigma1 || _step == Step.sigma3 ? "The device refused the session" : "The device refused to pair");
            SessionKeys keys = void;
            _channel.acknowledge_now();
            if (_pase)
            {
                if (!_pase.keys(keys))
                    return fail("The device did not prove the setup code");
                _channel.secure(keys, _local_session, _pase.peer_session, 0, 0);
                release();
                arm_fail_safe();
            }
            else
            {
                auto fabric = &_controller.get.fabric();
                _case.keys(*fabric, keys);
                _channel.secure(keys, _local_session, _case.peer_session, fabric.node, peer_id);
                release();
                if (_node_id)
                    enter(Step.ready);
                else
                {
                    TLVWriter none;
                    invoke(Step.complete, none);
                }
            }
        }
        else if (_step == Step.parameters && message.opcode == SecureOpcode.pbkdf_response)
        {
            if (!_pase.parameters(message.payload, _passcode))
                return fail("The device gave an answer we cannot use");
            enter(Step.hashing);
        }
        else if (_step == Step.pake && message.opcode == SecureOpcode.pake2)
        {
            const size_t length = _pase.pake3(message.payload, output);
            if (!length)
            {
                // tell the device, so that it does not wait for us
                static immutable ubyte[8] invalid_parameter = [1, 0, 0, 0, 0, 0, 2, 0];
                output[0 .. 8] = invalid_parameter;
                _channel.send(Protocol.secure_channel, SecureOpcode.status, 8, getTime());
                _code_refused = true;
                return fail("The setup code is wrong");
            }
            send(Step.proof, Protocol.secure_channel, SecureOpcode.pake3, length);
        }
        else if (_step == Step.sigma1 && message.opcode == SecureOpcode.sigma2)
            send(Step.sigma3, Protocol.secure_channel, SecureOpcode.sigma3,
                 _case.sigma3(_controller.get.fabric, peer_id, message.payload, output));
        else
            fail("The device gave an answer we did not ask for");
    }

    void arm_fail_safe()
    {
        ubyte[8] buffer = void;
        TLVWriter w = TLVWriter(buffer);
        w.unsigned(0, fail_safe_seconds);
        w.unsigned(1, 0);
        invoke(Step.arm, w);
    }

    void on_joining(ref Message message)
    {
        if (_step < Step.arm || _step > Step.complete)
            return fail("The device gave an answer we did not ask for");
        uint response;
        const(ubyte)[] fields;
        ubyte status = status_failure;
        if (message.protocol == Protocol.interaction && message.opcode == IMOpcode.invoke_response)
            status = read_response(message.payload, true, joining_path(_step), response, fields);
        if (!status && response != joining[_step - Step.arm].response)
            status = status_failure;

        ubyte[max_certificate + 48] buffer = void;
        TLVWriter w = TLVWriter(buffer);
        TLVReader r = TLVReader(fields);
        if (status == 0 && _step == Step.signing_request)
        {
            // the certificate signing request is in a structure that the device signed as well
            const(ubyte)[] elements;
            while (r.next())
            {
                if (r.tag == 0)
                    elements = r.bytes;
            }
            r = tlv_message(elements);
            bool found;
            while (r.next())
            {
                if (r.tag == 1)
                    found = find_public_key(r.bytes, _key);
            }
            if (!found)
                return fail("The device did not give its public key");
            ubyte[max_certificate] certificate = void;
            w.bytes(0, _controller.get.fabric.root_certificate(certificate));
            return invoke(Step.root, w);
        }

        // the others answer with a code that is 0 for success, but the root certificate with the status alone
        bool success = _step == Step.root;
        while (r.next())
        {
            if (r.tag == 0)
                success = r.type == TLVType.unsigned && !r.value;
        }
        if (status || !success)
        {
            log.warning("the device refused a commissioning command, with status ", status);
            return fail("The device refused to join the fabric");
        }

        auto fabric = &_controller.get.fabric();
        if (_step == Step.arm)
        {
            ubyte[32] nonce = void;
            if (!crypto_random_bytes(nonce))
                return fail("No random numbers");
            w.bytes(0, nonce);
            invoke(Step.signing_request, w);
        }
        else if (_step == Step.root)
        {
            ubyte[max_certificate] certificate = void;
            w.bytes(0, fabric.node_certificate(_new_node_id, _key, certificate));
            w.bytes(2, fabric.epoch_key);
            w.unsigned(3, fabric.node);
            w.unsigned(4, test_vendor);
            invoke(Step.certificate, w);
        }
        else if (_step == Step.certificate)
        {
            _channel.acknowledge_now();
            connect();
        }
        else
        {
            log.notice("joined the fabric as node ", _new_node_id);
            _node_id = _new_node_id;
            _code = null;
            _passcode = 0;
            mark_set!(typeof(this), [ "node-id", "code" ])();
            enter(Step.ready);
        }
    }

    void on_reply(ref Message message)
    {
        if (_requests.empty)
            return;
        const IMOpcode request = _requests[0].opcode;
        const bool report = message.opcode == IMOpcode.report && (request == IMOpcode.read || request == IMOpcode.subscribe);
        const flags = report ? read_report(message.payload, null) : ReportFlags.none;
        const bool response = message.opcode == request + 1 && request != IMOpcode.read;
        if (message.protocol != Protocol.interaction || flags & ReportFlags.invalid || !(report || response || message.opcode == IMOpcode.status))
        {
            log.warning("gave an answer that does not fit the request");
            return finish_request(null);
        }
        bool done = true;
        if (report)
        {
            if (request == IMOpcode.subscribe || flags & ReportFlags.more)
            {
                done = false;
                _channel.send(Protocol.interaction, IMOpcode.status, .write_status(_channel.payload, 0), getTime());
            }
            else if (!(flags & ReportFlags.no_answer))
                _channel.acknowledge_now(true);
        }
        if (done)
            finish_request(&message);
        else if (_requests[0].handler)
            _requests[0].handler(_requests[0].path, &message, false);
    }

    // The handler may make another request.
    void finish_request(const(Message)* message)
    {
        auto handler = _requests[0].handler;
        const Path path = _requests[0].path;
        _requests.remove(0);
        if (handler)
            handler(path, message, true);
    }

    void send_next()
    {
        if (_step != Step.ready || _channel.busy)
            return;
        if (_requests.empty)
            return _channel.release();
        if (!_channel.reserve())
            return fail("Out of memory");
        // the channel repeats it from a copy of its own
        Array!ubyte payload = _requests[0].payload.move;
        _channel.payload[0 .. payload.length] = payload[];
        _channel.send(Protocol.interaction, _requests[0].opcode, payload.length, getTime());
        arm_timer();
    }

    void arm_timer()
    {
        g_app.cancel(&on_timer);
        MonoTime when = getTime() + 1.msecs;
        if (_step == Step.hashing || _channel.next_deadline(when))
            g_app.schedule(when, &on_timer);
    }

    void on_timer(MonoTime)
    {
        const MonoTime now = getTime();
        if (_step == Step.hashing)
        {
            // the device chooses how much work this is: seconds on a slow chip
            while (!_pase.derive(16))
            {
                if (getTime() - now > 5.msecs)
                    return arm_timer();
            }
            send(Step.pake, Protocol.secure_channel, SecureOpcode.pake1, _pase.pake1(_channel.payload));
            arm_timer();
        }
        else if (_channel.tick(now))
            arm_timer();
        else
            fail("The device does not answer");
    }
}


package:

version (unittest) __gshared bool refuse_memory;

// Tests can make this fail.
auto allocate(T, Args...)(auto ref Args args)
{
    version (unittest)
    {
        if (refuse_memory)
            return typeof(alloc!T(forward!args)).init;
    }
    return alloc!T(forward!args);
}


private:

void wipe(T)(ref T* secrets)
{
    if (!secrets)
        return;
    secure_zero((cast(ubyte*)secrets)[0 .. T.sizeof]);
    free(secrets);
    secrets = null;
}

// The key is the only P-256 key in a signing request, so its fixed header finds it.
bool find_public_key(const(ubyte)[] request, ref P256Point key) pure
{
    static immutable ubyte[13] header = [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00];
    foreach (i; 0 .. request.length)
    {
        if (request.length - i < header.length + 65)
            break;
        if (request[i .. i + header.length] == header)
        {
            key = request[i + header.length .. $][0 .. 65];
            return true;
        }
    }
    return false;
}


version (unittest):
package:

import manager.secret : HashFunction;
import protocol.matter.test_device;

// A node with a simulated device. The handshakes have tests of their own, so this skips them.
struct TestNode
{
nothrow @nogc:
    MatterNode node;
    TestDevice device;

    void start()
    {
        _secret = Collection!Secret().create("matter-test");
        _secret.algorithm = HashFunction.plain_text;
        _secret.password = "an example secret for testing";
        _controller = Collection!MatterController().create("matter-test");
        _controller.secret = _secret;
        Collection!MatterController().update_all();
        assert(_controller.running);
        node = Collection!MatterNode().create("matter-test");
        node._channel.on_send = &device.from_channel;
        device.deliver = &node.receive;
        node.controller = _controller;
        assert(node.code(StringLit!"3497-011-2332") is null);
        assert(node.address(InetAddress(IPv6Addr.loopback, matter_port)) is null);
        update();
    }

    void update()
    {
        Collection!MatterNode().update_all();
    }

    void stop()
    {
        node.destroy();
        update();
        _controller.destroy();
        Collection!MatterController().update_all();
        _secret.destroy();
        Collection!Secret().update_all();
    }

    // Starts again, as far as the first message of the handshake.
    void attempt(MatterNode.Step first)
    {
        device.session = 0;
        node.restart();
        foreach (i; 0 .. 4)
        {
            if (node._step != first)
                update();
        }
        assert(node._step == first);
    }

    void secure()
    {
        SessionKeys keys = 7;
        node.release();
        node._channel.secure(keys, node._local_session, 0x2222, 77, 88);
        device.use_keys(keys, 0x2222, node._local_session, 88, 77);
    }

    void connect()
    {
        node.node_id = 5;
        attempt(MatterNode.Step.sigma1);
        secure();
        node.enter(MatterNode.Step.ready);
        update();
        assert(node.running);
    }

    // Answers with a command, whose only field is a code.
    void respond(ref const Path path, ubyte code = 0, ubyte opcode = IMOpcode.invoke_response, ushort protocol = Protocol.interaction)
    {
        ubyte[64] buffer = void;
        TLVWriter w = begin_response(buffer, 0, path);
        w.structure(1);
        w.unsigned(0, code);
        finish_response(w, opcode, protocol);
    }

    void respond_status(ref const Path path, ubyte status)
    {
        ubyte[64] buffer = void;
        TLVWriter w = begin_response(buffer, 1, path);
        w.structure(1);
        w.unsigned(0, status);
        finish_response(w, IMOpcode.invoke_response, Protocol.interaction);
    }

private:
    Secret _secret;
    MatterController _controller;

    static TLVWriter begin_response(ubyte[] buffer, int kind, ref const Path path)
    {
        TLVWriter w = TLVWriter(buffer);
        w.structure();
        w.flag(0, false);
        w.array(1);
        w.structure();
        w.structure(kind);
        w.list(0);
        w.unsigned(0, path.endpoint);
        w.unsigned(1, path.cluster);
        w.unsigned(2, path.id);
        w.end();
        return w;
    }

    void finish_response(ref TLVWriter w, ubyte opcode, ushort protocol)
    {
        foreach (i; 0 .. 5)
            w.end();
        assert(!w.failed);
        device.answer(protocol, opcode, w.buffer[0 .. w.length]);
    }
}

void test_joining(ref TestNode t)
{
    alias Step = MatterNode.Step;

    refuse_memory = true;
    t.start();
    assert(!t.node.running && !t.node._pase && !t.device.packets);
    assert(t.node.prop_read!(MatterNode, "last-failure")()[] == "Out of memory");
    refuse_memory = false;
    t.attempt(Step.parameters);
    assert(t.node._pase && t.device.request_opcode == SecureOpcode.pbkdf_request);

    void arm()
    {
        t.attempt(Step.parameters);
        t.secure();
        t.node.arm_fail_safe();
        assert(t.node._step == Step.arm && t.device.request_opcode == IMOpcode.invoke);
    }

    const Path armed = Path(0, 0x30, 0x01);
    static immutable Path[4] others = [Path(1, 0x30, 0x01), Path(0, 0x3E, 0x01), Path(0, 0x30, 0x05), Path(0, 0x30, 0x00)];
    foreach (ref path; others)
    {
        arm();
        t.respond(path);
        assert(t.node._step == Step.failed);
    }
    arm();
    t.respond(armed, 0, IMOpcode.write_response);
    assert(t.node._step == Step.failed);
    arm();
    t.respond(armed, 0, IMOpcode.invoke_response, 2);
    assert(t.node._step == Step.failed);
    arm();
    t.respond(armed, 1);
    assert(t.node._step == Step.failed);
    arm();
    t.respond_status(Path(0, 0x30, 0x00), 0);
    assert(t.node._step == Step.failed, "the code is missing");
    arm();
    t.respond(armed);
    assert(t.node._step == Step.signing_request);

    // only the root certificate is answered with a status
    t.node._step = Step.root;
    t.respond_status(Path(0, 0x3E, 0x0B), 0);
    assert(t.node._step == Step.certificate);

    // a session that is still open keeps its identifier when they start again from 1
    const ushort used = t.node._local_session;
    t.node._controller.get._session = cast(ushort)(used - 1);
    assert(t.node._controller.get.new_session() == cast(ushort)(used + 1));
    t.node._controller.get._session = ushort.max;
    assert(t.node._controller.get.new_session() != 0);
}
