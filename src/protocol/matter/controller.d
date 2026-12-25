module protocol.matter.controller;

version (matter):

import urt.array;
import urt.crypto.p256 : P256Point;
import urt.crypto.random;
import urt.encoding : hex_decode;
import urt.inet;
import urt.lifetime : move;
import urt.mem;
import urt.meta : AliasSeq;
import urt.string;
import urt.time;

import manager : g_app;
import manager.base;
import manager.collection;
import manager.features : has;
import manager.secret : Secret, secure_zero;

static if (has!"ble")
{
    import urt.driver.wpan : num_wpan;

    import protocol.ble.iface : BLEInterface;
    import protocol.matter.bluetooth;
}
import protocol.matter.case_;
import protocol.matter.channel;
import protocol.matter.discovery;
import protocol.matter.fabric;
import protocol.matter.failure;
import protocol.matter.im;
import protocol.matter.onboarding;
import protocol.matter.pase;
import protocol.matter.tlv;

import router.iface : BaseInterface;
import router.iface.endpoint : UDPEndpoint, UDPReceiveInfo, udp_open;

nothrow @nogc:


// Owns a fabric, and the UDP port its nodes are reached through.
final class MatterController : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("secret", secret),
                                 Prop!("interface", iface),
                                 Prop!("bluetooth", bluetooth));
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

    // Where to look for nodes that have no address of their own.
    final inout(BaseInterface) iface() inout pure
        => _iface.get;
    final void iface(BaseInterface value)
    {
        if (_iface.get is value)
            return;
        _iface = value;
        mark_set!(typeof(this), "interface")();
    }

    // How to reach a new device that a node adds to a network.
    final inout(BaseInterface) bluetooth() inout pure
        => _bluetooth.get;
    final const(char)[] bluetooth(BaseInterface value)
    {
        static if (has!"ble")
        {
            if (value && !dyn_cast!BLEInterface(value))
                return "Not a Bluetooth interface";
            if (_bluetooth.get !is value)
            {
                _bluetooth = value;
                mark_set!(typeof(this), "bluetooth")();
            }
            return null;
        }
        else
            return "This build has no Bluetooth";
    }

    // API...

    // Looks for devices that are on the fabric but have no node here. The handler gets the identifier of each, maybe more
    // than once, and 0 at the end. One search runs at a time: false when there is one already, or no way to look.
    bool find_unknown(Browser.Handler handler)
    {
        if (_browser || !running || !_iface.get || !_iface.get.running)
            return false;
        _browser = alloc!Browser();
        _on_unknown = handler;
        if (_browser.start(_iface.get, _fabric.compressed, &on_browsed))
            return true;
        stop_finding();
        return false;
    }

    // The handler is not called again.
    void stop_finding()
    {
        if (_browser)
            free(_browser);
        _browser = null;
        _on_unknown = null;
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
        if (_browser)
            on_browsed(0);
        _fabric = Fabric.init;
        return CompletionStatus.complete;
    }

package:

    ref const(Fabric) fabric() const pure
        => _fabric;

    ushort new_session()
    {
        if (++_session == 0)
            ++_session;
        return _session;
    }

    bool send(ref const InetAddress peer, const(ubyte)[] packet)
        => _endpoint && _endpoint.sendto(packet, peer) == packet.length;

private:
    enum min_secret = 16;

    ObjectRef!Secret _secret;
    UDPEndpoint* _endpoint;
    ObjectRef!BaseInterface _iface;
    ObjectRef!BaseInterface _bluetooth;
    Fabric _fabric;
    ushort _session;
    Browser* _browser;
    Browser.Handler _on_unknown;

    void on_browsed(ulong found)
    {
        auto handler = _on_unknown;
        if (!found)
            stop_finding();
        foreach (node; Collection!MatterNode().values)
        {
            if (found && node._controller.get is this && node.peer_id == found)
                return;
        }
        handler(found);
    }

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


// Delivers each message that answers a request. The last has `done` set, and is null when the node did not answer.
alias ReplyHandler = void delegate(const(Message)* message, bool done) nothrow @nogc;

enum Progress : ubyte
{
    idle,
    looking,
    pairing,
    giving_network,
    joining,            // the device is on its own, between Bluetooth and the network
    connecting,
    connected,
    failed,             // until the next attempt
}

alias ProgressHandler = void delegate() nothrow @nogc;

// A device on the fabric. One with a setup code and no node identifier is added to the fabric first.
final class MatterNode : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("controller", controller),
                                 Prop!("address", address),
                                 Prop!("code", code),
                                 Prop!("network", network),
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
        pause_scan(Duration.zero);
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
        set_last_failure(Failure.none);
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
        _refused.clear();
        mark_set!(typeof(this), "code")();
        set_last_failure(Failure.none);
        if (!_node_id)
            restart();
        return null;
    }

    // The dataset of the Thread network to add a new device to. Without one, the device must be on a network already.
    final inout(Secret) network() inout pure
        => _network.get;
    final void network(Secret value)
    {
        if (_network.get is value)
            return;
        _network = value;
        _code_refused = false;
        mark_set!(typeof(this), "network")();
        set_last_failure(Failure.none);
        if (!_node_id)
            restart();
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

    // Queues a request, whose payload is written by one of the functions in im.d.
    void request(IMOpcode opcode, const(ubyte)[] payload, ReplyHandler handler)
    {
        assert(running, "the node is not connected");
        _requests ~= Request(opcode, Array!ubyte(payload), handler);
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

    // Hears the reports of a subscription, which the watcher requests itself. There can be one watcher.
    bool watch(ReplyHandler watcher)
    {
        if (_watcher && _watcher !is watcher)
            return false;
        _watcher = watcher;
        return true;
    }

    void unwatch(ReplyHandler watcher)
    {
        forget(watcher);
        if (_watcher is watcher)
            _watcher = null;
    }

    Progress progress() const pure
    {
        final switch (_step)
        {
            case Step.idle:
                return Progress.idle;
            case Step.searching:
                return Progress.looking;
            case Step.parameters, Step.hashing, Step.pake, Step.proof, Step.arm, Step.signing_request, Step.root, Step.certificate:
                return Progress.pairing;
            case Step.add_network, Step.join_network:
                return Progress.giving_network;
            case Step.appearing:
                return Progress.joining;
            case Step.sigma1, Step.sigma3, Step.complete:
                return Progress.connecting;
            case Step.ready:
                return Progress.connected;
            case Step.failed:
                return Progress.failed;
        }
    }

    // The same as the property `last-failure`.
    Failure last_failure() const pure
        => _last_failure;

    // Called when `progress` has changed, but not when it goes back to idle. It must not change or destroy the node. There can be one handler, or null.
    void on_progress(ProgressHandler handler)
    {
        _on_progress = handler;
    }

protected:

    override bool validate() const pure
    {
        const controller = _controller.get;
        if (!controller || (_address.family != AddressFamily.ipv6 && !controller.iface))
            return false;
        return _node_id || (_passcode && !_code_refused && (!_network.get || (controller.bluetooth && controller.iface)));
    }

    override const(char)[] status_detail() const pure
    {
        if (_state == State.validate && _code_refused && !_node_id)
            return "The device refused the setup code";
        if (_state != State.starting)
            return null;
        final switch (progress)
        {
            case Progress.idle, Progress.connected:
                return null;
            case Progress.looking:
                return "Looking for the device";
            case Progress.pairing:
                return "Pairing";
            case Progress.giving_network:
                return "Giving the device its network";
            case Progress.joining:
                return "Waiting for the device to join the network";
            case Progress.connecting:
                return "Connecting";
            case Progress.failed:
                return _fail_reason;
        }
    }

    override CompletionStatus startup()
    {
        if (_step == Step.idle)
        {
            if (!_controller.get || !_controller.get.running)
                return CompletionStatus.continue_;
            _fabric = _controller.get.fabric.id;
            if (_network.get && !_node_id)
                begin_bluetooth();
            else if (_address.family == AddressFamily.ipv6)
                begin(_address);
            else
                search();
        }
        if (_step == Step.failed || !has_fabric)
            return CompletionStatus.error;
        return _step == Step.ready ? CompletionStatus.complete : CompletionStatus.continue_;
    }

    override CompletionStatus shutdown()
    {
        g_app.cancel(&on_timer);
        pause_scan(Duration.zero);
        _channel.close();
        _silence = 0;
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
        searching,
        parameters, hashing, pake, proof,               // PASE
        arm, signing_request, root, certificate,        // joining the fabric
        add_network, join_network, appearing,           // only over Bluetooth
        sigma1, sigma3,                                 // CASE
        complete,
        ready,
        failed,
    }

    enum fail_safe_seconds = 60;
    enum network_fail_safe_seconds = 150;               // it also has to join, and be found
    enum network_timeout = 60.seconds;
    enum join_time = 45.seconds;                        // a Bluetooth sensor is taken for lost after 60

    enum ushort test_vendor = 0xFFF1;

    struct Request
    {
        IMOpcode opcode;
        Array!ubyte payload;
        ReplyHandler handler;
    }

    ObjectRef!MatterController _controller;
    InetAddress _address;
    String _code;
    uint _passcode;
    ObjectRef!Secret _network;
    bool _code_refused;     // by the device at `address`
    Array!uint _refused;    // instances that were found instead
    uint _instance;
    Step _step;
    Failure _last_failure;
    bool _reached;          // the device, by the attempt that failed last
    ushort _local_session;
    ulong _fabric;
    ulong _node_id;
    ulong _new_node_id;     // while the device is joining
    P256Point _key;         // the device's, while it is joining
    Finder* _finder;
    static if (has!"ble")
        BluetoothLink* _link;
    Pase* _pase;
    Case* _case;
    Array!Request _requests;
    ReplyHandler _watcher;
    ProgressHandler _on_progress;
    uint _silence;          // seconds a subscribed device may be quiet, or 0
    MonoTime _silent;       // when it has been
    Channel _channel;

    void search()
    {
        BaseInterface link = _controller.get.iface;
        if (!link || !link.running)
            return fail(Failure.no_interface);
        enter(Step.searching);
        _finder = alloc!Finder();
        if (_node_id)
            _finder.find_node(link, _controller.get.fabric.compressed, _node_id, &on_found);
        else
        {
            SetupCode code;
            parse_setup_code(_code[], code);
            _finder.find_new(link, code, _refused[], &on_found);
        }
    }

    void on_found(const(InetAddress)* address)
    {
        if (!has_fabric)
            return fail(Failure.controller_stopped);
        if (!address)
            return fail(_step == Step.appearing ? Failure.did_not_join : _node_id ? Failure.not_on_network : _refused.empty ? Failure.not_found : Failure.not_found_again);
        const InetAddress peer = *address;
        _instance = _finder.instance;
        release();
        log.info("found at ", peer);
        begin(peer);
    }

    void begin(InetAddress peer)
    {
        pause_scan(Duration.zero);
        _channel.peer = peer;
        if (_node_id || _step == Step.appearing)
            connect();
        else
            pair();
        arm_timer();
    }

    // A device without a network is paired over Bluetooth, and then looked for on the network we gave it.
    void begin_bluetooth()
    {
        static if (has!"ble")
        {
            auto radio = dyn_cast!BLEInterface(_controller.get.bluetooth);
            if (!radio || !radio.running)
                return fail(Failure.bluetooth_down);
            // a device that has begun to join is out of reach for a while when it fails, so look for our own mistakes first
            BaseInterface link = _controller.get.iface;
            if (!link || !link.running)
                return fail(Failure.no_interface);
            ubyte[max_dataset] dataset = void;
            const bool valid = read_dataset(dataset) != 0;
            secure_zero(dataset);
            if (!valid)
                return fail(Failure.bad_dataset);
            SetupCode code;
            parse_setup_code(_code[], code);
            enter(Step.searching);
            _link = alloc!BluetoothLink();
            if (!_link.open(radio, code, _refused[], &on_link, &on_link_message))
                fail(Failure.bluetooth_busy);
        }
    }

    static if (has!"ble")
    {
        void on_link(Failure failure)
        {
            if (!has_fabric)
                return fail(Failure.controller_stopped);
            // a device may have to leave Bluetooth to join the network
            if (failure && _step == Step.join_network)
                return await_device();
            if (failure)
                return fail(failure);
            _instance = _link.instance;
            log.info("found over Bluetooth");
            pair();
            arm_timer();
        }

        void on_link_message(ubyte[] packet)
        {
            if (!has_fabric)
                return fail(Failure.controller_stopped);
            if (packet.length <= max_packet && valid_packet(packet) && _channel.matches(packet))
                receive(packet, _channel.peer);
        }
    }

    void await_device()
    {
        release();
        _channel.close();
        if (!has_fabric)
            return fail(Failure.controller_stopped);
        BaseInterface link = _controller.get.iface;
        if (!link || !link.running)
            return fail(Failure.no_interface);
        enter(Step.appearing);
        _finder = alloc!Finder();
        _finder.find_node(link, _controller.get.fabric.compressed, _new_node_id, &on_found, network_timeout);
    }

    // A device that is joining a network cannot get through to a radio that also scans for Bluetooth.
    void pause_scan(Duration time)
    {
        static if (has!"ble")
        {
            auto c = _controller.get;
            if (auto radio = num_wpan > 0 && c ? dyn_cast!BLEInterface(c.bluetooth) : null)
                radio.pause_scan(cast(void*)this, time);
        }
    }

    void pair()
    {
        // the console reads numbers as doubles, which hold an identifier exactly when its low half is zero
        ubyte[8] random = 0;
        if (!crypto_random_bytes(random[0 .. 4]) || !_channel.open(on_bluetooth))
            return fail(Failure.no_random);
        _new_node_id = .node_id(random);
        _local_session = _controller.get.new_session();
        _pase = alloc!Pase();
        send(Step.parameters, Protocol.secure_channel, SecureOpcode.pbkdf_request, _pase.request(_local_session, _channel.payload));
    }

    void connect()
    {
        if (!_channel.open())
            return fail(Failure.no_random);
        _local_session = _controller.get.new_session();
        _case = alloc!Case();
        send(Step.sigma1, Protocol.secure_channel, SecureOpcode.sigma1,
             _case.sigma1(_controller.get.fabric, peer_id, _local_session, _channel.payload));
    }

    bool on_bluetooth() const pure
    {
        static if (has!"ble")
            return _link !is null;
        else
            return false;
    }

    // Whether the controller is still on the fabric that we started with. Another secret makes it another fabric.
    bool has_fabric() const pure
        => _controller.get && _controller.get.running && _controller.get.fabric.id == _fabric;

    ulong peer_id() const pure
        => _node_id ? _node_id : _new_node_id;

    void release()
    {
        if (_finder)
            free(_finder);
        _finder = null;
        static if (has!"ble")
        {
            if (_link)
                free(_link);
            _link = null;
        }
        release_keys();
    }

    void release_keys()
    {
        wipe(_pase);
        wipe(_case);
    }

    bool send_packet(ref const InetAddress peer, const(ubyte)[] packet)
    {
        static if (has!"ble")
        {
            if (_link)
                return _link.send(packet);
        }
        auto c = _controller.get;
        return c && c.send(peer, packet);
    }

    void send(Step step, Protocol protocol, ubyte opcode, size_t length)
    {
        if (!length)
            return fail(Failure.bad_answer);
        enter(step);
        _channel.send(protocol, opcode, length, getTime());
    }

    void invoke(Step step, uint cluster, uint command, ref TLVWriter fields)
    {
        assert(!fields.failed);
        const Path path = Path(0, cluster, command);
        send(step, Protocol.interaction, IMOpcode.invoke, write_invoke(_channel.payload, path, fields.buffer[0 .. fields.length]));
    }

    void enter(Step step)
    {
        const Progress before = progress;
        _step = step;
        if (step == Step.ready)
            set_last_failure(Failure.none);
        write_status();
        if (_on_progress && progress != before)
            _on_progress();
    }

    void set_last_failure(Failure failure)
    {
        _reached = false;
        _last_failure = failure;
        prop_element(prop_index!(typeof(this), "last-failure")).try_write(failure.message);
    }

    void fail(Failure failure)
    {
        _fail_reason = failure.message;
        // a device that cannot be found may be one that failed before, and that reason says more
        if (_step != Step.searching || !_reached)
        {
            set_last_failure(failure);
            _reached = _step > Step.searching;
        }
        static if (has!"ble")
        {
            if (_link)
                _link.close();
        }
        _channel.close();
        pause_scan(Duration.zero);
        enter(Step.failed);
        if (_state == State.running)
            restart_deferred();
    }

    void on_message(ref Message message)
    {
        if (message.unsolicited)
        {
            if (message.protocol == Protocol.secure_channel && message.opcode == SecureOpcode.status)
            {
                if (_step == Step.join_network)
                    await_device();
                else
                    fail(Failure.closed_session);
            }
            else if (message.protocol == Protocol.interaction && message.opcode == IMOpcode.report && _silence)
            {
                _silent = getTime() + _silence.seconds;
                if (_watcher)
                    _watcher(&message, false);
            }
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
                return fail(_step == Step.sigma1 || _step == Step.sigma3 ? Failure.refused_session : Failure.refused_pairing);
            SessionKeys keys = void;
            _channel.acknowledge_now();
            if (_pase)
            {
                if (!_pase.keys(keys))
                    return fail(Failure.code_not_proven);
                _channel.secure(keys, _local_session, _pase.peer_session, 0, 0);
                release_keys();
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
                    invoke(Step.complete, 0x30, 0x04, none);
                }
            }
        }
        else if (_step == Step.parameters && message.opcode == SecureOpcode.pbkdf_response)
        {
            if (!_pase.parameters(message.payload, _passcode))
                return fail(Failure.bad_answer);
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
                // a short code may have found somebody else's device
                if (!on_bluetooth && _address.family == AddressFamily.ipv6)
                    _code_refused = true;
                else
                    _refused ~= _instance;
                return fail(Failure.wrong_code);
            }
            send(Step.proof, Protocol.secure_channel, SecureOpcode.pake3, length);
        }
        else if (_step == Step.sigma1 && message.opcode == SecureOpcode.sigma2)
            send(Step.sigma3, Protocol.secure_channel, SecureOpcode.sigma3,
                 _case.sigma3(_controller.get.fabric, peer_id, message.payload, output));
        else
            fail(Failure.unexpected_answer);
    }

    void arm_fail_safe()
    {
        ubyte[8] buffer = void;
        TLVWriter w = TLVWriter(buffer);
        w.unsigned(0, on_bluetooth ? network_fail_safe_seconds : fail_safe_seconds);
        w.unsigned(1, 0);
        invoke(Step.arm, 0x30, 0x00, w);
    }

    void on_joining(ref Message message)
    {
        Path path;
        const(ubyte)[] fields;
        ubyte status = status_failure;
        if (message.opcode == IMOpcode.invoke_response)
            status = read_response(message.payload, true, path, fields);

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
                return fail(Failure.no_public_key);
            ubyte[max_certificate] certificate = void;
            w.bytes(0, _controller.get.fabric.root_certificate(certificate));
            return invoke(Step.root, 0x3E, 0x0B, w);
        }

        // the other commands answer with a status, or with a code that is 0 for success
        while (r.next())
        {
            if (r.tag == 0 && r.value)
                status = status_failure;
        }
        if (status)
        {
            log.warning("the device refused a commissioning command, with status ", status);
            return fail(_step == Step.add_network || _step == Step.join_network ? Failure.refused_network : Failure.refused_fabric);
        }

        auto fabric = &_controller.get.fabric();
        if (_step == Step.arm)
        {
            ubyte[32] nonce = void;
            if (!crypto_random_bytes(nonce))
                return fail(Failure.no_random);
            w.bytes(0, nonce);
            invoke(Step.signing_request, 0x3E, 0x04, w);
        }
        else if (_step == Step.root)
        {
            ubyte[max_certificate] certificate = void;
            w.bytes(0, fabric.node_certificate(_new_node_id, _key, certificate));
            w.bytes(2, fabric.epoch_key);
            w.unsigned(3, fabric.node);
            w.unsigned(4, test_vendor);
            invoke(Step.certificate, 0x3E, 0x06, w);
        }
        else if (_step == Step.certificate && on_bluetooth)
        {
            ubyte[max_dataset] dataset = void;
            const size_t length = read_dataset(dataset);
            if (!length)
                return fail(Failure.bad_dataset);
            w.bytes(0, dataset[0 .. length]);
            invoke(Step.add_network, 0x31, 0x03, w);
            secure_zero(dataset);
            secure_zero(buffer);
        }
        else if (_step == Step.add_network)
        {
            ubyte[max_dataset] dataset = void;
            w.bytes(0, find_tlv(dataset[0 .. read_dataset(dataset)], dataset_name));
            secure_zero(dataset);
            pause_scan(join_time);
            invoke(Step.join_network, 0x31, 0x06, w);
        }
        else if (_step == Step.join_network)
            await_device();
        else if (_step == Step.certificate)
        {
            _channel.acknowledge_now();
            connect();
        }
        else if (_step == Step.complete)
        {
            log.notice("joined the fabric as node ", _new_node_id);
            _node_id = _new_node_id;
            _code = null;
            _passcode = 0;
            mark_set!(typeof(this), [ "node-id", "code" ])();
            _channel.acknowledge_now();
            enter(Step.ready);
        }
        else
            fail(Failure.unexpected_answer);
    }

    size_t read_dataset(ref ubyte[max_dataset] dataset)
    {
        const secret = _network.get;
        if (!secret || !secret.allow_service("thread") || secret.plaintext.length > 2 * max_dataset)
            return 0;
        const ptrdiff_t length = hex_decode(secret.plaintext, dataset[]);
        if (length > 0 && find_tlv(dataset[0 .. length], dataset_name).length == 8 && find_tlv(dataset[0 .. length], dataset_key).length == 16)
            return length;
        secure_zero(dataset);
        return 0;
    }

    void on_reply(ref Message message)
    {
        if (_requests.empty)
            return;
        if (message.protocol != Protocol.interaction)
            return fail(Failure.unexpected_answer);
        bool done = true;
        if (message.opcode == IMOpcode.report)
        {
            const flags = read_report(message.payload, (ref const Path, const(TLVReader)*, ubyte) {});
            if (_requests[0].opcode == IMOpcode.subscribe || flags & ReportFlags.more)
            {
                done = false;
                _channel.send(Protocol.interaction, IMOpcode.status, .write_status(_channel.payload, 0), getTime());
            }
            else if (!(flags & ReportFlags.no_answer))
                _channel.acknowledge_now(true);
        }
        else if (message.opcode == IMOpcode.subscribe_response)
        {
            // the longest time between two reports, and time to repeat a lost one
            _silence = 20;
            TLVReader r = tlv_message(message.payload);
            while (r.next())
            {
                if (r.tag == 2)
                    _silence += cast(ushort)r.value;
            }
            _silent = getTime() + _silence.seconds;
        }
        if (done)
            finish_request(&message);
        else if (_requests[0].handler)
            _requests[0].handler(&message, false);
    }

    // The handler may make another request.
    void finish_request(const(Message)* message)
    {
        auto handler = _requests[0].handler;
        _requests.remove(0);
        if (handler)
            handler(message, true);
    }

    void send_next()
    {
        if (_step != Step.ready || _channel.busy || _requests.empty)
            return;
        ubyte[] output = _channel.payload;
        const(ubyte)[] payload = _requests[0].payload[];
        output[0 .. payload.length] = payload[];
        _channel.send(Protocol.interaction, _requests[0].opcode, payload.length, getTime());
        arm_timer();
    }

    void arm_timer()
    {
        g_app.cancel(&on_timer);
        MonoTime when = getTime() + 1.msecs;
        const bool due = _step == Step.hashing || _channel.next_deadline(when);
        if (_silence && (!due || _silent < when))
            when = _silent;
        if (due || _silence)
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
        else if (_channel.tick(now) && !(_silence && now >= _silent))
            arm_timer();
        else if (_step == Step.join_network)
            await_device();
        else
            fail(Failure.no_answer);
    }
}


private:

// of a Thread network, as a list of TLVs
enum max_dataset = 254;
enum ubyte dataset_name = 2;    // the extended PAN identifier, by which the device knows the network
enum ubyte dataset_key = 5;

const(ubyte)[] find_tlv(const(ubyte)[] tlvs, ubyte type) pure
{
    while (tlvs.length >= 2 && tlvs.length - 2 >= tlvs[1])
    {
        if (tlvs[0] == type)
            return tlvs[2 .. 2 + tlvs[1]];
        tlvs = tlvs[2 + tlvs[1] .. $];
    }
    return null;
}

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
