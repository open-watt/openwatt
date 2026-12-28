module manager.sync.encoder;

// SyncEncoder - abstract interface for per-encoding serialization.
//
// Two concrete implementations planned:
//   - JsonEncoder   (text frames, operator/browser-facing, self-describing)
//   - BinaryEncoder (packed binary, BL808 D0/M0 shmem ring, throughput-critical)
//
// Encoders are singletons at module scope - no collection, no lifecycle, no
// configurable state. A SyncPeer references one via a `SyncEncoderKind` enum
// property; `encoder_for(kind)` resolves to the singleton instance.
//
// Outbound: router calls encode_* for events; tick_dirty runs per-peer per-tick
// for the property fast path.
// Inbound: peer hands received bytes to decode_and_dispatch, which reads the
// kind tag, decodes fields, and calls the matching inbound_* free function in
// manager.sync (the SyncModule* namespace).

import urt.log;
import urt.meta.enuminfo : VoidEnumInfo;
import urt.string;
import urt.time : SysTime, unix_time_ns;
import urt.variant;

import manager.base;
import manager.collection : CID;
import manager.console.session : ClientFeatures;
import manager.element : Element;
import manager.expression : NamedArgument;
import manager.series : DataFormat, RecordBlock, SeriesKind, ValueType;
import manager.sync.peer;


nothrow @nogc:


// Selector used on SyncPeer properties + CLI. Resolves to the singleton
// SyncEncoder via `encoder_for(kind)`. Kept as a plain enum so CLI args
// parse as strings (`encoder=json`) and property state stays compact.
enum SyncEncoderKind : ubyte
{
    binary,
    json,
}

enum uint model_protocol_version = 3;   // 3: reads answer with seq-tagged vals

// the seq of every increment's vals, as a session has one open at a time; no request takes it, and it fits a signed int
enum uint increment_seq = int.max;

enum SyncConsoleEvent : ubyte
{
    open,
    input,
    output,
    terminal,
    close,
    closed,
}

struct SyncConsoleTerminal
{
    ushort width;
    ushort height;
    ClientFeatures features;
    const(char)[] type;
}

alias SampleAt = void delegate(uint i, out ulong t_ms, out Variant v) nothrow @nogc;

// Set at SyncModule.init() once singleton encoders exist.
__gshared SyncEncoder[SyncEncoderKind.max + 1] g_encoders;

pragma(inline, true)
SyncEncoder encoder_for(SyncEncoderKind kind) nothrow @nogc
    => g_encoders[kind];


// Decoded `type` form-1 payload: strings straight off the wire, resolved to a
// local DataFormat by the module (enum names resolve against pushed dictionaries).
struct WireFormat
{
    const(char)[] type;
    const(char)[] series;
    const(char)[] unit;
    const(char)[] enum_name;
    Variant min;
    Variant max;
    Variant step;
    uint rate;
    ubyte count = 1;
}

const(char)[] value_type_name(ValueType t) pure
{
    final switch (t) with (ValueType)
    {
        case bool_: return "bool";
        case u8:    return "u8";
        case s8:    return "s8";
        case u16:   return "u16";
        case s16:   return "s16";
        case u32:   return "u32";
        case s32:   return "s32";
        case u64:   return "u64";
        case s64:   return "s64";
        case f32:   return "f32";
        case f64:   return "f64";
        case char_: return "char";
        case user:  return "user";
    }
}

bool value_type_from_name(const(char)[] s, out ValueType t)
{
    static foreach (m; __traits(allMembers, ValueType))
    {
        if (s[] == value_type_name(__traits(getMember, ValueType, m))[])
        {
            t = __traits(getMember, ValueType, m);
            return true;
        }
    }
    return false;
}

bool wire_serialisable(ref const DataFormat f) pure
    => f.clock is null && (f.type != ValueType.user || (f.is_scalar && f.user_type.name.length &&
                           f.user_type.variant !is null && f.user_type.text_round_trip));

const(char)[] wire_type_name(ref const DataFormat f)
{
    import urt.mem.temp : tconcat;

    if (f.type == ValueType.user)
        return tconcat("user:", f.user_type.name);
    return value_type_name(f.type);
}

bool value_type_from_wire(const(char)[] s, out ValueType t, out const(char)[] user_name)
{
    const(char)[] tail = s;
    const(char)[] base = tail.split!':';
    if (base[] == "user")
    {
        if (tail.empty)
            return false;
        t = ValueType.user;
        user_name = tail;
        return true;
    }
    return tail.empty && value_type_from_name(base, t);
}

// Reset frames carry no value - the contract is that the receiver knows the
// init value from the type's properties. This assert proves the contract holds
// at the moment we omit the value: the local prop value at emit time must
// equal the declared default. Divergence here would silently desync mirrors.
debug void assert_reset_matches_init(BaseObject obj, ref const Property p) nothrow @nogc
{
    if (!p.get)
        return;
    Variant scratch;
    if (auto def = p.default_value(scratch))
    {
        Variant cur = p.get(obj, p);
        assert(cur == *def, "encode_reset: prop value diverges from declared default");
    }
}


abstract class SyncEncoder
{
nothrow @nogc:

    alias log = Log!"sync.encoder";

    // Registry (identity)
    //
    // Introduces an object to the peer: binds our session handle to its (name, type)
    // and announces all three. Local ids never travel - every other verb cites the
    // object by the session handle this established. Handle values stay small and
    // dense, so the binary encoder can varint them.

    abstract void encode_add_name(SyncPeer peer, BaseObject obj);

    // Mirror protocol - object lifecycle

    // Encoder walks obj.properties() and reads each via p.get while
    // encoding. No pre-extracted prop list is passed in.
    abstract void encode_bind(SyncPeer peer, BaseObject obj, uint seq);
    abstract void encode_unbind(SyncPeer peer, CID target, uint seq);

    // Request the peer create an authoritative object of this type. `props`
    // carries the full initial state - name is one of the properties -
    // because object construction is atomic with validation; if any setter
    // fails the object is torn down. Creating then separately setting would
    // expose the object in a transiently-invalid state.
    abstract void encode_create(SyncPeer peer, const(char)[] type, NamedArgument[] props, uint seq);
    abstract void encode_destroy(SyncPeer peer, CID target, uint seq);

    // Mirror protocol - state + property

    abstract void encode_state(SyncPeer peer, CID target, StateSignal sig);

    // Single-property update. For the fast path (dirty flush batched per object)
    // the encoder composes its own frame shape inside tick_dirty; these are the
    // per-event shape used for correlated echoes and request responses.
    abstract void encode_set(SyncPeer peer, BaseObject obj, size_t prop_index, uint seq);

    // Forwarding variant - used when we're a mid-hub relaying a set to the
    // authoritative peer. We don't apply locally (authority might reject), so
    // the value has to travel as an explicit Variant rather than being read
    // from a local obj.
    abstract void encode_set(SyncPeer peer, CID target, const(char)[] prop_name, ref const Variant value, uint seq);

    abstract void encode_reset(SyncPeer peer, CID target, const(char)[] prop_name, uint seq);

    // Commands + errors + enum schema

    abstract void encode_cmd(SyncPeer peer, uint seq, const(char)[] text);
    // the send's result: a refused frame was not sent
    abstract int encode_result(SyncPeer peer, uint seq, ref const Variant value, const(char)[] out_text);
    abstract void encode_error(SyncPeer peer, uint seq, const(char)[] text);

    // Completion request for a partial command line; answered synchronously with
    // the candidate tokens plus the line extended by their common prefix.
    abstract void encode_suggest(SyncPeer peer, uint seq, const(char)[] text);
    abstract void encode_suggestions(SyncPeer peer, uint seq, const(String)[] suggestions, const(char)[] completed);

    // the send's result: a refused frame was not sent
    abstract int encode_console(SyncPeer peer, uint seq, SyncConsoleEvent event, const(char)[] data = null, SyncConsoleTerminal terminal = SyncConsoleTerminal());
    // console output that fits one frame of the session's segment, however it encodes
    abstract size_t console_payload(SyncPeer peer) const;

    abstract void encode_sub(SyncPeer peer, const(char)[] pattern);
    abstract void encode_unsub(SyncPeer peer, const(char)[] pattern);

    abstract void encode_enum_req(SyncPeer peer, const(char)[] type_name, uint seq);
    abstract void encode_enum(SyncPeer peer, const(char)[] type_name, ref const Variant members, uint seq);

    abstract void encode_log_sub(SyncPeer peer, Severity max_severity, bool off, const(char)[] tag);
    // true consumes the line, including a permanent size loss; false retains it for retry.
    // A loss notice is retained if it cannot fit; it must not count itself as a loss.
    abstract bool encode_log(SyncPeer peer, const(char)[] line, bool loss_notice = false);

    // Time sync (clock discipline over the channel)
    //
    // Pull: a remote sends time_req to its authority and stashes its own send
    // time keyed by seq; the authority answers time_resp with its receive and
    // transmit wall times (unix ns) plus its current timebase version. Push:
    // when the authority's clock steps it sends time_push carrying the new
    // version and the signed delta - latency-independent, so no round trip.

    abstract void encode_time_req(SyncPeer peer, uint seq);
    abstract void encode_time_resp(SyncPeer peer, uint seq, ulong recv_ns, ulong xmit_ns, uint ver);
    abstract void encode_time_push(SyncPeer peer, uint ver, long delta_ns);

    // Model plane (data-model space): hello negotiation, push-only schema
    // interning, node introduction and value feed. Handle resolution and
    // interning decisions stay on the peer; encoders only serialize.

    abstract int encode_hello(SyncPeer peer);
    abstract void encode_identity(SyncPeer peer);

    // Peering claim (docs/PEERING.draft.md): authority asks the member to bind to
    // its cluster. The member answers res(seq) or err(seq, "claimed"/"access_denied").
    // auth proves the fleet key against the member's hello nonce; key carries the
    // fleet key itself, sent only when adopting a factory member (the TOFU handover).
    abstract void encode_claim(SyncPeer peer, uint seq, const(char)[] cluster, uint priority, const(char)[] auth, const(char)[] key);

    abstract void encode_model_sub(SyncPeer peer, uint seq, const(char[])[] patterns, bool once);
    abstract void encode_model_set(SyncPeer peer, uint seq, SyncHandle h, ref const Variant value);

    // form 1: intern a format under a session ft id
    abstract void encode_type_format(SyncPeer peer, uint ft, ref const DataFormat fmt);
    // form 2: a named type's dictionary, pushed before the first format that cites it
    abstract void encode_type_enum(SyncPeer peer, const(char)[] name, const(VoidEnumInfo)* info);

    // `templates` is the root-first '/'-joined component template of every node the path crosses
    abstract void encode_add(SyncPeer peer, SyncHandle h, const(char)[] path, const(char)[] node_class, const(char)[] templates, uint ft, Element* e, ulong peer_id);

    // an element's leading samples the send limit holds, tagged with the seq of the read or increment they belong to; 0 when refused for now (an unsendable sample goes as lost)
    abstract uint encode_samples(SyncPeer peer, SyncHandle h, ulong lost, uint available, scope SampleAt sample, uint seq = 0);

    final uint encode_val_block(SyncPeer peer, SyncHandle h, ref const RecordBlock blk, uint seq = 0)
    {
        void sample(uint i, out ulong t_ms, out Variant v)
        {
            t_ms = unix_time_ns(blk.time(i)) / 1_000_000;
            v = blk.box(i);
        }
        return encode_samples(peer, h, blk.lost, blk.count, &sample, seq);
    }

    // a null value says the value stopped being known at t
    final bool encode_val(SyncPeer peer, SyncHandle h, ref Variant v, SysTime t, uint seq = 0)
    {
        void sample(uint, out ulong t_ms, out Variant value)
        {
            t_ms = unix_time_ns(t) / 1_000_000;
            value = v;
        }
        return encode_samples(peer, h, 0, 1, &sample, seq) != 0;
    }

    final bool encode_val(SyncPeer peer, SyncHandle h, Element* e, uint seq = 0)
    {
        Variant v = e.value;
        return encode_val(peer, h, v, e.last_update, seq);
    }

    // with an increment's seq, closes it behind its vals; false when refused for now
    abstract bool encode_res(SyncPeer peer, uint seq);
    abstract void encode_res(SyncPeer peer, uint seq, ref const Variant value);
    abstract void encode_err(SyncPeer peer, uint seq, const(char)[] code, const(char)[] text);

    // Inbound entry point
    //
    // One frame at a time. Reads the kind tag, decodes the frame, and calls
    // the matching inbound_* in manager.sync - which operates on SyncModule
    // state. For bind/create frames, the encoder's decode loop emits a bind
    // (or create) call followed by zero or more set calls, one per prop.
    //
    // No intermediate SyncMessage / SyncEvent struct. No PropReader.

    abstract void decode_and_dispatch(SyncPeer peer, const(ubyte)[] frame);

    // Per-peer per-tick property flush
    //
    // Walks peer._bound; for each object with props_dirty != 0, emits one or
    // more frames carrying the dirty property values. Frame shape is fully the
    // encoder's choice - per-property for JSON readability, packed per-object
    // for binary efficiency.
    //
    // Clears the dirty bits on emit.

    abstract void tick_dirty(SyncPeer peer);

protected:
    // a read's vals go on the control plane, a feed's wait behind it
    static TxQueue samples_queue(uint seq) pure
        => seq && seq != increment_seq ? TxQueue.control : TxQueue.val;

    final void warn_unsendable(SyncPeer peer, SyncHandle h)
    {
        import urt.mem.temp : tconcat;
        if (peer.first_sighting(tconcat("val:", h)))
            log.warning("a value of handle ", h, " exceeds the largest message peer '", peer.name[], "' takes; sent as lost");
    }
}

unittest
{
    ValueType t;
    const(char)[] name;
    assert(value_type_from_wire("u16", t, name) && t == ValueType.u16 && name.empty);
    assert(value_type_from_wire("user:SysTime", t, name) && t == ValueType.user && name[] == "SysTime");
    assert(!value_type_from_wire("user", t, name));
    assert(!value_type_from_wire("user:", t, name));
    assert(!value_type_from_wire("u16:extra", t, name));
    assert(!value_type_from_wire("mystery", t, name));

    import urt.typereg : find_type_by_name;

    auto dt = find_type_by_name("dt");
    assert(dt);
    DataFormat user = DataFormat(ValueType.user, SeriesKind.held, dt);
    assert(wire_serialisable(user));
    assert(wire_type_name(user)[] == "user:dt");
    user.count = 2;
    assert(!wire_serialisable(user));
}
