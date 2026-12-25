module protocol.matter.channel;

version (matter):

import urt.crypto.aes_ccm;
import urt.crypto.random;
import urt.endian : littleEndianToNative, nativeToEndian;
import urt.inet;
import urt.mem;
import urt.rand : rand;
import urt.time;

nothrow @nogc:


enum matter_port = 5540;
enum max_packet = 1280;
enum channel_response_timeout = 30.seconds;

enum Protocol : ushort
{
    secure_channel,
    interaction,
}

enum SecureOpcode : ubyte
{
    ack = 0x10,
    pbkdf_request = 0x20,
    pbkdf_response = 0x21,
    pake1 = 0x22,
    pake2 = 0x23,
    pake3 = 0x24,
    sigma1 = 0x30,
    sigma2 = 0x31,
    sigma3 = 0x32,
    status = 0x40,
}

enum IMOpcode : ubyte
{
    status = 0x01,
    read = 0x02,
    subscribe = 0x03,
    subscribe_response = 0x04,
    report = 0x05,
    write = 0x06,
    write_response = 0x07,
    invoke = 0x08,
    invoke_response = 0x09,
}

struct Message
{
    ushort protocol;
    ubyte opcode;
    bool unsolicited;       // opens an exchange, rather than answering ours
    ubyte[] payload;
}

// The first half goes from the session's initiator to its responder. The last 16 bytes are the attestation challenge.
alias SessionKeys = ubyte[48];

// One session with one peer, and the single exchange that we may have open on it.
// Our messages are repeated until the peer acknowledges them, and its messages are acknowledged and delivered once.
struct Channel
{
    alias SendHandler = bool delegate(ref const InetAddress peer, const(ubyte)[] packet) nothrow @nogc;
    alias MessageHandler = void delegate(ref Message message) nothrow @nogc;

nothrow @nogc:
    @disable this(this);

    ~this()
    {
        close();
    }

    InetAddress peer;
    SendHandler on_send;
    MessageHandler on_message;

    // Starts afresh without encryption, for the handshake that agrees keys.
    bool open()
    {
        ubyte[14] random = void;
        if (!reserve() || !crypto_random_bytes(random))
            return false;
        reset(0, 0);
        _local_node = load!ulong(random, 0) >> 1 | 1;
        _counter = load!uint(random, 8) >> 4;
        _exchange = load!ushort(random, 12);
        return true;
    }

    // Continues on the session the handshake agreed. We are always its initiator.
    void secure(ref const SessionKeys keys, ushort local_session, ushort peer_session, ulong local_node, ulong peer_node)
    {
        reset(local_session, peer_session);
        _tx_key = keys[0 .. 16];
        _rx_key = keys[16 .. 32];
        _local_node = local_node;
        _peer_node = peer_node;
    }

    void close()
    {
        reset(0, 0);
        _local_node = 0;
        _tx_key = 0;
        _rx_key = 0;
        release();
    }

    // Makes sure that there is a payload to write to. open() does so too.
    bool reserve()
    {
        if (!_packet)
            _packet = cast(ubyte[])alloc(max_packet);
        return _packet !is null;
    }

    // Gives the memory for the payload back until the next message.
    void release()
    {
        assert(!_open, "the message may have to be repeated");
        if (_packet)
            free(_packet);
        _packet = null;
    }

    // Whether an answer is still to come.
    bool busy() const pure
        => _open;

    // Where to write the next message. It is what the last message is repeated from, so do not write while busy.
    ubyte[] payload() pure
        => _packet[header_space .. $ - tag_length];

    // Sends the payload as a new request, or from the message handler as the next message of the same exchange.
    void send(Protocol protocol, ubyte opcode, size_t length, MonoTime now)
    {
        assert(!_open, "one exchange at a time");
        if (protocol == Protocol.interaction && !_local_session)
            return;             // never in the clear
        // a handshake is one exchange, and an interaction only goes on with a status
        if (protocol == Protocol.interaction && (!_continue || opcode != IMOpcode.status))
        {
            acknowledge_now();
            ++_exchange;
            _answering = false;
        }
        _continue = false;
        _ack_owed = false;
        const(ubyte)[] sent = encode(_packet, _exchange, ExchangeFlag.initiator | ExchangeFlag.reliable | (_answering ? ExchangeFlag.ack : 0),
                                      _ack, protocol, opcode, length);
        _start = cast(ushort)(header_space - _header);
        _length = cast(ushort)sent.length;
        _open = true;
        _tries = 1;
        _backoff = retry_interval;
        _pending = _counter;
        _response_deadline = now + channel_response_timeout;
        _retry = now + jitter(_backoff);
        on_send(peer, sent);
    }

    // Whether the packet belongs to this channel. The header must be complete.
    bool matches(const(ubyte)[] packet) const pure
    {
        const ushort session = load!ushort(packet, 1);
        if (session != _local_session)
            return false;
        return session || (_local_node && (packet[0] & 7) == 1 && packet.length >= 16 && load!ulong(packet, 8) == _local_node);
    }

    // `packet` is decrypted in place. The handler may close this channel or secure it, but not free it.
    void receive(ubyte[] packet, ref const InetAddress source, MonoTime now)
    {
        const uint counter = load!uint(packet, 4);
        size_t at = 8 + (packet[0] & 4 ? 8 : 0) + (packet[0] & 3 ? 8 : 0);
        if (_local_session)
        {
            ubyte[13] nonce = nonce_of(packet[3], counter, _peer_node);
            if (packet.length < at + tag_length || !aes_ccm(_rx_key, nonce, packet, at, tag_length, true))
                return;
            packet = packet[0 .. $ - tag_length];
        }
        if (packet.length < at + 6)
            return;
        const ubyte flags = packet[at];
        const ushort exchange = load!ushort(packet, at + 2);
        Message message = Message(load!ushort(packet, at + 4), packet[at + 1], (flags & ExchangeFlag.initiator) != 0);
        at += 6;
        if (flags & ExchangeFlag.vendor)
            at += 2;
        if (packet.length < at + (flags & ExchangeFlag.ack ? 4 : 0))
            return;

        const bool ours = !message.unsolicited && exchange == _exchange;
        if (flags & ExchangeFlag.ack)
        {
            if (ours && load!uint(packet, at) == _pending)
                _tries = 0;
            at += 4;
        }
        message.payload = packet[at .. $];

        const bool reliable = (flags & ExchangeFlag.reliable) != 0;
        const bool fresh = accept(counter);
        // the peer may move, but a late packet from its old address must not move it back
        if (fresh && _local_session && counter == _peer_counter)
            peer = source;
        const bool deliver = fresh && (flags & ExchangeFlag.vendor) == 0 &&
            (message.protocol != Protocol.secure_channel || message.opcode != SecureOpcode.ack);

        if (message.unsolicited)
        {
            // A report is answered with a status, which is sent again if the report is: that is what makes it reliable.
            const bool report = message.protocol == Protocol.interaction && message.opcode == IMOpcode.report && !(flags & ExchangeFlag.vendor);
            if (reliable)
                acknowledge(exchange, 0, counter, report && !suppresses_response(message.payload));
            if (deliver)
                on_message(message);
            return;
        }

        if (deliver && ours && _open)
        {
            _tries = 0;
            _open = false;
            _continue = true;
            _ack_owed = reliable;
            _answering = reliable;
            _ack = counter;
            const uint generation = _generation;
            on_message(message);
            if (generation != _generation)
                return;
            _continue = false;
            if (!_ack_owed)
                return;
            _ack_owed = false;
        }
        if (reliable)
            acknowledge(exchange, ExchangeFlag.initiator, counter, false);
    }

    // Acknowledges the message being handled now, for a handler that changes the session.
    // `success` answers a report that ends its exchange.
    void acknowledge_now(bool success = false)
    {
        if (!_ack_owed)
            return;
        _ack_owed = false;
        acknowledge(_exchange, ExchangeFlag.initiator, _ack, success);
    }

    // Repeats the last message when it is due. False when the peer does not answer.
    bool tick(MonoTime now)
    {
        if (!_open)
            return true;
        if (now >= _response_deadline)
            return false;
        if (_tries && now >= _retry)
        {
            if (_tries == max_tries)
                return false;
            if (_tries++ > 1)
                _backoff = _backoff * 8 / 5;
            _retry = now + jitter(_backoff);
            on_send(peer, _packet[_start .. _start + _length]);
        }
        return true;
    }

    // When tick() has something to do.
    bool next_deadline(out MonoTime when) const pure
    {
        when = _tries && _retry < _response_deadline ? _retry : _response_deadline;
        return _open;
    }

private:
    enum header_space = 28;     // the longest headers we send: 16 for the message, 10 for the exchange
    enum tag_length = 16;
    enum max_tries = 5;
    enum uint retry_interval = 550;     // the default idle interval of 500 ms, and a tenth

    enum ExchangeFlag : ubyte
    {
        initiator = 0x01,
        ack = 0x02,
        reliable = 0x04,
        vendor = 0x10,
    }

    ulong _local_node, _peer_node;
    ushort _local_session, _peer_session;
    ubyte[16] _tx_key, _rx_key;
    uint _counter;
    uint _generation;

    uint _peer_counter;
    uint _peer_seen;            // which of the 32 counters before that have been used
    bool _peer_synced;

    bool _open;
    bool _continue;             // the exchange goes on if the handler sends
    bool _ack_owed;
    bool _answering;            // our next message has the acknowledgement again, in case the first was lost
    ushort _exchange;
    ubyte _tries;               // 0 once acknowledged
    ubyte _header;
    ushort _start, _length;
    uint _ack;
    uint _pending;
    uint _backoff;
    MonoTime _retry, _response_deadline;

    ubyte[] _packet;

    void reset(ushort local_session, ushort peer_session)
    {
        ++_generation;
        _local_session = local_session;
        _peer_session = peer_session;
        _peer_synced = false;
        _open = false;
        _continue = false;
        _ack_owed = false;
        _answering = false;
        _tries = 0;
    }

    Duration jitter(uint ms)
        => (ms + rand() % (ms / 4)).msecs;

    // Puts the headers in front of the payload, and encrypts it on a secure session.
    const(ubyte)[] encode(ubyte[] packet, ushort exchange, uint flags, uint ack, ushort protocol, ubyte opcode, size_t length)
    {
        size_t at = header_space;
        if (flags & ExchangeFlag.ack)
        {
            at -= 4;
            store(packet, at, ack);
        }
        at -= 6;
        packet[at] = cast(ubyte)flags;
        packet[at + 1] = opcode;
        store(packet, at + 2, exchange);
        store(packet, at + 4, protocol);
        const size_t text = at;
        if (!_local_session)
        {
            at -= 8;
            store(packet, at, _local_node);
        }
        at -= 8;
        packet[at] = _local_session ? 0 : 4;
        store(packet, at + 1, _peer_session);
        packet[at + 3] = 0;
        store(packet, at + 4, ++_counter);
        _header = cast(ubyte)(header_space - at);

        size_t end = header_space + length;
        if (_local_session)
        {
            end += tag_length;
            ubyte[13] nonce = nonce_of(0, _counter, _local_node);
            aes_ccm(_tx_key, nonce, packet[at .. end], text - at, tag_length, false);
        }
        return packet[at .. end];
    }

    void acknowledge(ushort exchange, ubyte flags, uint counter, bool success)
    {
        ubyte[header_space + 8 + tag_length] packet = void;
        static immutable ubyte[8] status = [0x15, 0x24, 0x00, 0x00, 0x24, 0xFF, im_revision, 0x18];
        size_t length;
        if (success)
        {
            packet[header_space .. header_space + 8] = status;
            length = 8;
        }
        on_send(peer, encode(packet, exchange, flags | ExchangeFlag.ack, counter, success ? Protocol.interaction : Protocol.secure_channel,
                             success ? IMOpcode.status : SecureOpcode.ack, length));
    }

    // False for a counter that has been used, or is too old to tell.
    bool accept(uint counter)
    {
        if (!_peer_synced || counter > _peer_counter)
        {
            const uint ahead = _peer_synced ? counter - _peer_counter : 0;
            _peer_seen = ahead - 1 < 32 ? (_peer_seen << 1 | 1) << (ahead - 1) : 0;
            _peer_synced = true;
            _peer_counter = counter;
            return true;
        }
        const uint behind = _peer_counter - counter;
        if (behind - 1 >= 32)
            return false;
        const uint bit = 1u << (behind - 1);
        const bool fresh = !(_peer_seen & bit);
        _peer_seen |= bit;
        return fresh;
    }
}

enum ubyte im_revision = 11;

// Whether this is a unicast packet whose version and options we know, with its header complete.
bool valid_packet(const(ubyte)[] packet) pure
    => packet.length >= 8 && !(packet[0] & 0xF8) && (packet[0] & 3) < 2 && !packet[3] &&
       packet.length >= 8 + (packet[0] & 4 ? 8 : 0) + (packet[0] & 3 ? 8 : 0);


private:

T load(T)(const(ubyte)[] bytes, size_t at) pure
    => bytes[at .. $][0 .. T.sizeof].littleEndianToNative!T;

void store(T)(ubyte[] bytes, size_t at, T value) pure
{
    bytes[at .. at + T.sizeof] = value.nativeToEndian!true;
}

ubyte[13] nonce_of(ubyte security, uint counter, ulong node) pure
{
    ubyte[13] nonce = void;
    nonce[0] = security;
    store(nonce, 1, counter);
    store(nonce, 5, node);
    return nonce;
}

bool suppresses_response(const(ubyte)[] report)
{
    import protocol.matter.tlv;

    TLVReader r = tlv_message(report);
    while (r.next())
    {
        if (r.tag == 4)
            return r.value != 0;
    }
    return false;
}
