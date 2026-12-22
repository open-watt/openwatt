module manager.sync;

// SyncModule - the singleton hub.
//
// Holds cross-peer state: the peer list, the authority map (CID → SyncPeer for
// proxies only), pending-forwards for correlation of routed requests, and the
// next-seq counter. Drives the per-tick property flush. Hooks into global
// object lifecycle to emit registry deltas and state signals.
//
// All state lives on the Module instance. Encoders call the inbound_* methods
// after decoding a frame. Local machinery calls the on_object_* hooks on
// object lifecycle events. Nothing below ever constructs a SyncMessage.
//
// Known gaps (not smoke-tested end-to-end yet):
//
//   - Rename propagation: nothing broadcasts a locally-authoritative rename.
//     Session handles are rename-stable (bound to the object, not the name),
//     so this is one "rename" verb {handle, new_name} plus a global renamed
//     hook (analogous to register_object_lifecycle_handler) when needed.
//   - inbound_enum doesn't correlate pending enum_req forwards - currently
//     latent (no outbound enum_req emitter exists yet).
//
// Soft / wasteful but correct:
//
//   - Create to a `from` that also matches a subscription pattern sends three
//     frames: add_name (redundant - `from` initiated), bind(seq=0) from the
//     auto-bind path, bind(seq=correlation) from inbound_create. Receivers
//     should dedup on CID. Fixing properly means stashing the correlation
//     seq before coll.create fires its signal.
//   - Hub-of-hubs re-fan in inbound_bind emits add_name to all peers except
//     `from`, including peers that already know the CID. Idempotent waste.
//
// Structural concerns worth eyeballing under real traffic:
//
//   - No loop defense for multi-hop rings. inbound_bind skips `from` in its
//     re-fan (kills A↔B echoes), but a longer cycle (A→B→C→A) isn't defended.
//     Star topologies are fine; arbitrary graphs aren't.
//   - inbound_set authority-sync path: obj.set marks dirty, then echo_set
//     clears the bit after emit. If tick_dirty interleaves we could in
//     principle double-emit - think it's fine because echo_set clears under
//     the same sync slot, but worth watching.

import urt.array;
import urt.lifetime;
import urt.log;
import urt.map;
import urt.mem;
import urt.meta.enuminfo : enum_from_key, make_enum_info, VoidEnumInfo;
import urt.meta.nullable;
import urt.string;
import urt.time;
import urt.variant;


import manager;
import manager.base;
import manager.collection;
import manager.component : Component;
import manager.device : Device, DeviceBuilder, DeviceLifecycleEvent, register_device_lifecycle_handler;
import manager.element : Access, Cursor, Element, ElementLifecycleEvent, register_element_lifecycle_handler,
                         sample_from_double, SampleUpdate, Subscriber, sweep_dirty;
import manager.id : EID;
import manager.path : Address, match_path, pattern_matches, walk_elements, walk_elements_until;
import manager.series : Constraint, DataFormat, format_info, FormatId, RecordBlock, register_format, Scalar,
                        SeriesKind, unbox_scalar, valid, value_compatible, ValueType;
import manager.console;
import manager.console.command : CommandState, CommandCompletionState;
import manager.console.session;
import manager.plugin;
import manager.features;
import manager.log;
import manager.syslog;
import manager.system : hostname;
import manager.sync.binary_encoder;
import manager.sync.console;
import manager.sync.discovery : PeerRole;
import manager.sync.encoder;
import manager.sync.json_encoder;
import manager.sync.peering : SyncPeeringModule;
import manager.sync.peer;
static if (has!"rdp")
    import manager.sync.udp_server;
static if (has!"websocket")
    import manager.sync.ws_server;

import router.iface;
import router.iface.packet;

nothrow @nogc:


// Time-sync cadence for a remote pulling from its authority.
enum Duration time_poll_interval    = seconds(17 * 60);
enum Duration time_retry_interval   = seconds(30);
enum Duration time_response_timeout = seconds(4);


enum PendingKind : ubyte
{
    cmd,
    create,
    destroy,
    enum_req,
    set,
    reset,
    model_set,
    local_set,
}

struct PendingForward
{
    SyncPeer    origin;       // peer that originated the request
    uint        origin_seq;   // seq assigned by origin peer
    PendingKind kind;
    SyncPeer    dest;
}

// a command run for a peer: its output goes out as console frames under the command's seq, then its result
struct InboundCmd
{
nothrow @nogc:
    uint seq;
    ProducerSession session;
    SyncConsoleStream stream;
    CommandState command;
    Variant result;
    bool cancelled;

    this(this) @disable;

    void wake()
    {
        stream.tx_handler(&session.produce);
    }

    void retire()
    {
        stream.release_tx_handler(&session.produce);
        session.release();
        g_app.console.destroy_session(session);
        stream.close_from_peer();
        stream.destroy();
        free(&this);
    }
}

alias CaptureFrameHandler = void delegate(uint id, SyncPeer peer, const(char)[] iface, PacketDirection direction, ulong elapsed_us, PacketType type, const(char)[] header, const(ubyte)[] payload) nothrow @nogc;
alias CaptureStatusHandler = void delegate(uint id, SyncPeer peer, const(char)[] error) nothrow @nogc;

struct PendingCapture
{
    SyncPeer peer;
    CaptureFrameHandler frame_handler;
    CaptureStatusHandler status_handler;
}

struct SyncModule
{
    mixin DeclareStaticModule!"sync";
    static __gshared SyncModule module_state;
nothrow @nogc:

    Array!SyncPeer             peers;
    Map!(ulong, ubyte)         sync_pins;   // EID.raw -> the shared pin's cursor id
    Map!(CID, SyncPeer)        authority;         // only remote auth; absence = local
    Map!(uint, PendingForward) pending_forwards;
    Map!(uint, PendingSyncConsole) pending_sync_consoles;
    Map!(uint, PendingCapture) pending_captures;
    uint                       next_seq;
    uint                       _timebase_version;  // our version as a clock authority
    SyncPeer                   _applying_push;     // peer whose delta push we're applying

    void init()
    {
        g_app.register_enum!SyncEncoderKind();

        g_json_encoder = alloc!JsonEncoder(&this);
        g_encoders[SyncEncoderKind.json] = g_json_encoder;
        g_binary_encoder = alloc!BinaryEncoder(&this);
        g_encoders[SyncEncoderKind.binary] = g_binary_encoder;

        g_app.console.register_collection!SyncPeer();
        static if (has!"rdp")
            g_app.console.register_collection!UDPSyncServer();
        static if (has!"websocket")
            g_app.console.register_collection!WebSocketSyncServer();

        g_app.console.register_command!(sync_log_sub, "log-sub")("/sync", &this);
        g_app.console.register_command!(sync_model_sub, "model-sub")("/sync", &this);
        g_app.console.register_command!(sync_console, "console")("/sync", &this);
        g_app.console.register_command!(sync_capture, "capture")("/sync", &this);

        set_log_hostname(hostname[]);

        register_object_lifecycle_handler(&on_object_lifecycle);
        register_object_state_handler(&on_object_state);
        register_element_lifecycle_handler(&on_element_lifecycle);
        register_device_lifecycle_handler(&on_device_lifecycle);
        subscribe_clock_change(&on_clock_step);
    }

    void deinit()
    {
        unsubscribe_clock_change(&on_clock_step);
    }

    void update()
    {
        static if (has!"rdp")
            Collection!UDPSyncServer().update_all();
        static if (has!"websocket")
            Collection!WebSocketSyncServer().update_all();
        Collection!SyncPeer().update_all();

        each_running_peer((SyncPeer p) { tick_peer(p); });

        // Live model feeds: drain the per-tick dirty sweep into per-peer pending
        // sets, then send each pending node's records from its position.
        bool feeds = false;
        foreach (p; peers[])
        {
            if (!p._model_subs.empty)
            {
                feeds = true;
                break;
            }
        }
        if (feeds)
        {
            sweep_dirty((ref Element e) {
                EID node = e.ensure_eid();
                if (!node)
                    return;
                foreach (p; peers[])
                {
                    if (!p._model_subs.empty && (node.raw in p._live_nodes) !is null)
                        mark_pending_val(p, node);
                }
            });
            each_running_peer((SyncPeer p) { flush_pending_vals(p); });
        }
        each_running_peer((SyncPeer p) { p.flush_bundle(); });

        poll_time_authorities();

        // a result follows the command's output, once the peer has it all, waiting out the control plane's backpressure
        for (size_t n = 0; n < peers.length; ++n)
        {
            SyncPeer p = peers[n];
            for (size_t i = 0; i < p._commands.length; )
            {
                InboundCmd* cmd = p._commands[i];
                if (cmd.command)
                {
                    if (cmd.command.update() < CommandCompletionState.finished)
                    {
                        ++i;
                        continue;
                    }
                    cmd.result = cmd.command.result;
                    free(cmd.command);
                    cmd.command = null;
                }
                if (!cmd.cancelled)
                {
                    // a stream that failed has dropped its peer, and its output can no longer drain
                    bool lost = cmd.stream.peer is null;
                    if (!lost && (!cmd.session.idle || cmd.stream.tx_queued() != 0 || p.tx_blocked()))
                    {
                        ++i;
                        continue;
                    }
                    // a refusal past backpressure is final: the result exceeds the peer's message size, or the transport is gone
                    SyncEncoder encoder = encoder_for(p._encoder);
                    if (lost)
                        encoder.encode_error(p, cmd.seq, "command output could not be sent");
                    else if (encoder.encode_result(p, cmd.seq, cmd.result, "") < 0)
                        encoder.encode_error(p, cmd.seq, "result too large for the peer");
                }
                cmd.retire();
                p._commands.remove(i);
            }
        }
    }

    void attach_peer(SyncPeer p)
    {
        foreach (existing; peers[])
            if (existing is p)
                return;
        peers ~= p;

        p._intro_table = 0;
        p._intro_slot = 1;
        p._introducing = true;
        p.arm_tx();
    }

    // removal-safe walk for transmitting bodies: a refused send may detach the peer under it
    void each_running_peer(scope void delegate(SyncPeer p) nothrow @nogc fn)
    {
        for (size_t i = 0; i < peers.length; )
        {
            SyncPeer p = peers[i];
            if (p.running)
                fn(p);
            if (i < peers.length && peers[i] is p)
                ++i;
        }
    }

    void tick_peer(SyncPeer p)
    {
        if (p._introducing)
            return;
        encoder_for(p._encoder).tick_dirty(p);
        p.flush_logs();
    }

    void flush_pending_vals(SyncPeer p)
    {
        if (p._pending_vals.empty)
            return;
        SyncEncoder enc = encoder_for(p._encoder);
        uint gen = p.begin_burst();
        size_t kept;
        foreach (i, node; p._pending_vals[])
        {
            // behind a refused bundle the rest stay pending
            if (p.bundle_kept())
            {
                foreach (rest; p._pending_vals[i .. $])
                    p._pending_vals[][kept++] = rest;
                break;
            }
            Element* e = resolve_element(node);
            SyncHandle h = p.handle_of(node);
            bool done = true;
            if (e && h != SyncPeer.invalid_handle)
            {
                done = e.has_history ? send_live(p, enc, e, h, gen) : send_register(p, enc, e, h);
                if (!p.send_ok(gen))
                    return;   // the session went down under the burst; its pending set went with it
                update_pin(e, node);
            }
            if (!done)
                p._pending_vals[][kept++] = node;
            else if (SyncPeer.LiveNode* live = node.raw in p._live_nodes)
                live.pending = false;
        }
        p._pending_vals.resize(kept);
    }

    // false while the val backlog has no room for the rest; the node stays pending for the next tick
    static bool send_live(SyncPeer p, SyncEncoder enc, Element* e, SyncHandle h, uint gen)
    {
        EID node = e.ensure_eid();
        SyncPeer.LiveNode* next = node.raw in p._live_nodes;
        if (!next)
            return true;
        ulong position = next.position;
        bool told_gap = next.told_gap;
        bool done = send_records(p, enc, e, h, position, told_gap, SysTime(ulong.max), 0, gen);
        // Sending can detach the session and invalidate the map entry.
        if (SyncPeer.LiveNode* live = node.raw in p._live_nodes)
        {
            live.position = position;
            live.told_gap = told_gap;
        }
        return done;
    }

    // vals, tagged with seq when they answer a read; false while there is no room, with position where the walk resumes
    static bool send_records(SyncPeer p, SyncEncoder enc, Element* e, SyncHandle h, ref ulong position, ref bool told_gap, SysTime to, uint seq, uint gen)
    {
        auto c = e.open_series_cursor(position);
        scope (exit) e.close_series_cursor(c);
        for (;;)
        {
            if (p.tx_blocked())
                return false;
            RecordBlock blk = c.next(256);
            // a gap sits at a bucket boundary, and blocks never span one; at head it is an ended tail
            SysTime gap;
            if (!told_gap && e.gap_before(blk.count ? blk.first_index : position, gap) && gap <= to)
            {
                Variant unknown;
                if (!enc.encode_val(p, h, unknown, gap, seq))
                    return false;
                if (!p.send_ok(gen))
                    return true;
                told_gap = true;
            }
            while (blk.count && blk.time(blk.count - 1) > to)
                --blk.count;
            if (!blk.count)
                return true;
            uint sent = enc.encode_val_block(p, h, blk, seq);
            if (!sent)
                return false;
            if (!p.send_ok(gen))
                return true;
            told_gap = false;
            position = blk.first_index + sent;
            c.seek(position);
        }
    }

    // the mean of each of a reduced range's spans that holds numeric records, from span sub.range_cursor on
    static bool send_points(SyncPeer p, SyncEncoder enc, Element* e, SyncHandle h, ref SyncPeer.PendingSub sub, uint gen)
    {
        import manager.record : mean_spans, Sample;

        ulong from = sub.from_ms * 1_000_000;
        ulong to = sub.to_ms * 1_000_000;
        ulong width = (to - from) / sub.points + 1;
        Sample[32] means = void;
        void sample(uint i, out ulong t_ms, out Variant v)
        {
            t_ms = means[i].time / 1_000_000;
            v = sample_from_double(*e.data_format, means[i].value);
        }
        for (;;)
        {
            if (p.tx_blocked())
                return false;
            uint n = mean_spans(e, from, to, width, sub.range_cursor, means[]);
            if (!n)
                return true;
            uint sent = enc.encode_samples(p, h, 0, n, &sample, sub.seq);
            if (!sent)
                return false;
            if (!p.send_ok(gen))
                return true;
            sub.range_cursor = (means[sent - 1].time - from) / width + 1;
        }
    }

    // a store-less held element's only record is its register: position 0 until sent, then 1,
    // which is where the register lands when a store is created. An unset register is no record:
    // the peer is told the value is unknown and the position stays.
    static bool send_register(SyncPeer p, SyncEncoder enc, Element* e, SyncHandle h)
    {
        EID node = e.ensure_eid();
        SyncPeer.LiveNode* next = node.raw in p._live_nodes;
        if (!next || next.position || next.told_gap || e.data_format.kind == SeriesKind.point || e.last_update == SysTime())
            return true;
        bool valued = e.has_value;
        if (!enc.encode_val(p, h, e))
            return false;
        if (SyncPeer.LiveNode* live = node.raw in p._live_nodes)
        {
            if (valued)
                live.position = 1;
            else
                live.told_gap = true;
        }
        return true;
    }

    // a read starts at the record holding at from_ms, without one at the latest record of either kind
    static ulong read_start(Element* e, ulong from_ms)
        => from_ms ? e.index_for_time(from_unix_time_ns(from_ms * 1_000_000)) : e.record_count ? e.record_count - 1 : 0;

    // a held element's stream starts at its latest record, an event series' at the next event
    static ulong live_start(Element* e)
        => e.data_format.kind == SeriesKind.point || !e.record_count ? e.record_count : e.record_count - 1;

    // one pinned cursor per stored element, at the lowest position a peer has yet to send
    void update_pin(Element* e, EID node)
    {
        ulong low = ulong.max;
        foreach (p; peers[])
        {
            if (SyncPeer.LiveNode* live = node.raw in p._live_nodes)
            {
                if (live.position < low)
                    low = live.position;
            }
        }
        ubyte* id = node.raw in sync_pins;
        if (low == ulong.max)
        {
            if (id)
            {
                Cursor c = Cursor(e, 0, *id);
                e.close_series_cursor(c);
                sync_pins.remove(node.raw);
            }
            return;
        }
        if (!e.has_history)
            return;
        if (!id)
        {
            sync_pins.insert(node.raw, e.open_series_cursor(low, true).id);
            return;
        }
        Cursor c = Cursor(e, low, *id);
        c.seek(low);
    }

    bool produce(SyncPeer p)
    {
        if (p._introducing && p.remote_ready)
        {
            if (pump_introductions(p))
                return true;
            if (p._introducing)
                return false;
        }
        if (p._binding || p._unbind_cursor)
        {
            if (pump_binds(p))
                return true;
            if (p._binding || p._unbind_cursor)
                return false;
        }
        return pump_model_intro(p);
    }

    bool pump_binds(SyncPeer p)
    {
        uint gen = p.begin_burst();
        while (!p.tx_blocked())
        {
            if (p._unbind_cursor > p._bound.length)
                p._unbind_cursor = cast(uint)p._bound.length;
            if (p._unbind_cursor)
            {
                BaseObject obj = p._bound[--p._unbind_cursor];
                if (!subscribed(p, obj))
                {
                    unbind_from_peer(p, obj);
                    if (!p.send_ok(gen))
                        return false;
                }
                continue;
            }
            if (!p._binding)
                return false;
            BaseObject obj = next_object(p._bind_table, p._bind_slot);
            if (!obj)
            {
                p._binding = false;
                return false;
            }
            if (visible_to(p, obj) && subscribed(p, obj) && (!bind_to_peer(p, obj) || !p.send_ok(gen)))
                return false;
        }
        return p.tx_full();
    }

    bool visible_to(SyncPeer p, BaseObject obj)
    {
        auto upstream = obj.id in authority;
        return obj._typeInfo.syncable && (!obj._is_remote || (upstream && *upstream !is p));
    }

    static bool subscribed(SyncPeer p, BaseObject obj)
    {
        foreach (ref pattern; p._subscriptions[])
            if (pattern_matches(pattern[], obj))
                return true;
        return false;
    }

    bool pump_introductions(SyncPeer p)
    {
        SyncEncoder enc = encoder_for(p._encoder);
        uint gen = p.begin_burst();
        while (!p.tx_blocked())
        {
            BaseObject obj = next_object(p._intro_table, p._intro_slot);
            if (!obj)
            {
                p._introducing = false;
                return false;
            }
            if (!visible_to(p, obj))
                continue;
            if (p.handle_of(obj) != SyncPeer.invalid_handle)
                continue;   // the lifecycle hook announced it while the walk was paused
            enc.encode_add_name(p, obj);
            if (!p.send_ok(gen))
                return false;
        }
        return p.tx_full();
    }

    bool pump_model_intro(SyncPeer p)
    {
        SyncEncoder enc = encoder_for(p._encoder);
        uint gen = p.begin_burst();

        // Draining pending subscriptions makes room for the remaining rescan.
        for (;;)
        {
            pump_live_rescan(p);
            if (p._pending_subs.empty && p._pending_live.empty && p._pending_refresh.empty)
                return false;

            // Refresh existing handles before introducing nodes with their current shape.
            while (!p._pending_refresh.empty)
            {
                if (!pump_refresh(p, enc, p._pending_refresh[0], gen))
                    return p.send_ok(gen) && p.tx_full();
                p._pending_refresh.remove(0);
            }

            while (!p._pending_live.empty)
            {
                if (p.tx_blocked())
                    return p.tx_full();
                Element* e = resolve_element(p._pending_live[0]);
                if (e && !authored_by(p, e))
                {
                    char[256] buf = void;
                    ptrdiff_t len = e.full_path(buf);
                    if (len > 0 && len <= buf.length && !introduce_element(p, enc, e, buf[0 .. len], gen))
                        return p.tx_full();
                }
                if (!p.send_ok(gen))
                    return false;
                p._pending_live.remove(0);
            }

            while (!p._pending_subs.empty)
            {
                ref sub = p._pending_subs[0];
                bool starved = false;

                uint device_index = 0;
                foreach (dev; g_app.devices.values)
                {
                    if (device_index < sub.device_cursor)
                    {
                        ++device_index;
                        continue;
                    }
                    if (!dev.cid || dev.private_)
                    {
                        ++device_index;
                        ++sub.device_cursor;
                        continue;
                    }

                    if (!sub.device_sent)
                    {
                        if (p.tx_blocked())
                        {
                            starved = true;
                            break;
                        }
                        if (match_path(sub.pattern[], dev.id[]))
                            introduce_device(p, enc, dev);
                        if (!p.send_ok(gen))
                            return false;
                        sub.device_sent = true;
                    }

                    uint match_index = 0;
                    bool complete = walk_elements_until(dev, sub.pattern[], (Element* e, const(char)[] path)
                    {
                        if (match_index++ < sub.element_cursor)
                            return true;
                        if (authored_by(p, e))
                        {
                            ++sub.element_cursor;
                            return true;
                        }
                        if (p.tx_blocked())
                            return false;
                        if (sub.arm)
                        {
                            track_live(p, e, sub.from_ms);
                            if (!introduce_element(p, enc, e, path, gen))
                                return false;
                        }
                        else if (!send_range(p, enc, e, path, gen, sub))
                            return false;
                        ++sub.element_cursor;
                        return p.send_ok(gen);
                    });
                    if (!p.send_ok(gen))
                        return false;
                    if (!complete)
                    {
                        starved = true;
                        break;
                    }

                    ++device_index;
                    ++sub.device_cursor;
                    sub.element_cursor = 0;
                    sub.device_sent = false;
                }

                if (starved)
                    return p.tx_full();

                // a request's last pattern closes it
                if (p._pending_subs.length == 1 || p._pending_subs[1].seq != sub.seq)
                {
                    if (p.tx_blocked())
                        return p.tx_full();
                    enc.encode_res(p, sub.seq);
                    if (!p.send_ok(gen))
                        return false;
                }
                p._pending_subs.remove(0);
            }
        }
    }

    void detach_peer(SyncPeer p)
    {
        ++p._session_gen;   // any burst spanning this teardown is dead, even if its sends succeeded
        p._send_failed = true;   // condemned until the replacement session's startup
        p.remote_ready = false;
        get_module!SyncPeeringModule.peer_detached(p);

        // Destroy proxies we held on this peer's behalf.
        while (!p._authoritative.empty)
            destroy_proxy(p, p._authoritative[$ - 1]);
        while (!p._bound.empty)
            unbind_from_peer(p, p._bound[$ - 1], 0, false);
        p._subscriptions.clear();
        p._introduced.clear();
        p._adopted.clear();
        p._warned_name_count = 0;
        p._remote_caps = 0;
        p._remote_max_message = 0;
        p._remote_segment = 0;
        p._remote_node_id = 0;
        p._remote_role = PeerRole.none;
        p.clear_fragments();
        p._remote_nonce_set = false;
        p._local_nonce_set = false;   // a reconnect is a new session; fresh nonce
        p._ft_sent.clear();
        p._next_ft = 0;
        p._enums_sent.clear();
        p._ft_recv.clear();
        p.detach_model_bindings();
        p._model_subs.clear();
        Array!ulong armed;
        foreach (raw; p._live_nodes.keys)
            armed ~= raw;
        p.disarm_all();
        foreach (raw; armed[])
        {
            EID node;
            node.raw = raw;
            if (Element* e = resolve_element(node))
                update_pin(e, node);
        }
        p._pending_vals.clear();
        p._pending_subs.clear();
        p._pending_live.clear();
        p._pending_refresh.clear();
        p._live_rescan = false;
        p._rescan_cursor = 0;
        p._binding = false;
        p._unbind_cursor = 0;

        if (p._console_session)
        {
            SyncConsoleStream stream = dyn_cast!SyncConsoleStream(p._console_session.stream);
            if (stream)
                stream.detach_peer();
            g_app.console.destroy_session(p._console_session);
            p._console_session = null;
            p._console_seq = 0;
        }

        Array!uint pending_console;
        foreach (kvp; pending_sync_consoles[])
            if (kvp.value.peer is p)
                pending_console ~= kvp.key;
        foreach (seq; pending_console[])
        {
            PendingSyncConsole pending = pending_sync_consoles[seq];
            pending_sync_consoles.remove(seq);
            pending.handler(seq, null, true);
        }

        // forwards die with either endpoint; a dead destination answers the origin with err
        Array!uint doomed;
        Array!PendingForward stranded;
        foreach (kvp; pending_forwards[])
        {
            if (kvp.value.origin is p || kvp.value.dest is p)
            {
                doomed ~= kvp.key;
                if (kvp.value.origin && kvp.value.origin !is p)
                    stranded ~= kvp.value;
            }
        }
        foreach (k; doomed[])
            pending_forwards.remove(k);
        foreach (ref f; stranded[])
        {
            if (f.origin.running)
            {
                if (f.kind == PendingKind.model_set)
                    encoder_for(f.origin._encoder).encode_err(f.origin, f.origin_seq, "not_authoritative", "writer detached");
                else
                    encoder_for(f.origin._encoder).encode_error(f.origin, f.origin_seq, "authority detached");
            }
        }

        doomed.clear();
        foreach (kvp; pending_captures[])
        {
            if (kvp.value.peer is p)
            {
                if (kvp.value.status_handler)
                    kvp.value.status_handler(kvp.key, p, "peer disconnected");
                doomed ~= kvp.key;
            }
        }
        foreach (k; doomed[])
            pending_captures.remove(k);

        debug assert(p._commands.empty, "detach with in-flight inbound commands; shutdown must drain them first");

        foreach (i, existing; peers[])
        {
            if (existing is p)
            {
                peers.remove(i);
                break;
            }
        }
    }

    // Inbound: registry

    void inbound_add_name(SyncPeer from, SyncHandle handle, const(char)[] name, const(char)[] type)
    {
        // Reserves local identity for the peer's announced name and binds their
        // session handle to it. No proxy yet - bind is what materialises one.
        if (!from.adoptable(handle))
        {
            warn_unusable_handle(from, "add_name from '", handle);
            return;
        }
        // an accepted handle always advances the table, even when the name can't be
        // reserved, or every handle behind it reads as sparse
        EID local = EID.invalid;
        auto rt = type in g_app.types;
        if (!rt)
        {
            if (from.first_sighting(type))
                log.warning("add_name from '", from.name[], "' with unknown type '", type, "'");
        }
        else if (rt.type_info.is_abstract)
            warn_abstract_type(from, "add_name from '", type);
        else
        {
            ubyte type_idx = cast(ubyte)rt.type_info.collection_id;
            local = EID(item_table(type_idx).reserve(name, type_idx));
        }
        from.adopt(handle, local);
    }

    // Inbound: mirror lifecycle

    void inbound_bind(SyncPeer from, CID target, const(char)[] type, uint seq)
    {
        BaseObject proxy = get_item(target);

        // First-time bind: materialize proxy. add_name already reserved the
        // CID (value=null); alloc+add will plug the proxy object into that
        // slot and fire signal_object_created (which our handler ignores for
        // remote objects).
        if (!proxy)
        {
            auto rt = type in g_app.types;
            if (!rt)
            {
                if (from.first_sighting(type))
                    log.warning("bind from '", from.name[], "' for unknown type '", type, "' - cannot materialize proxy for CID ", target.raw);
                return;
            }
            const(CollectionTypeInfo)* ti = rt.type_info;
            if (ti.is_abstract)
            {
                warn_abstract_type(from, "bind from '", type);
                return;
            }

            const(char)[] name = get_id(target)[];
            if (name.length == 0)
            {
                log.warning("bind from '", from.name[], "' for CID ", target.raw, " with no prior add_name");
                return;
            }

            BaseCollection coll = BaseCollection(ti);
            proxy = coll.alloc(name, ObjectFlags.remote);
            if (!proxy)
            {
                log.warning("bind from '", from.name[], "' - alloc failed for '", name, "' (", type, ")");
                return;
            }
            coll.add(proxy);

            authority[target] = from;
            from._authoritative ~= proxy;
        }
        else if (proxy._is_remote)
        {
            // Re-bind of an existing proxy (e.g. authority reset state).
            // Authority should still be `from`; warn if it's drifted.
            auto pp = target in authority;
            if (!pp || *pp !is from)
                log.warning("bind re-announce for '", proxy.name[], "' from a different peer than current authority");
        }
        else
        {
            // Bind targeting a local authoritative object - protocol violation.
            log.warning("bind from '", from.name[], "' targeting our local '", proxy.name[], "' - ignoring");
            return;
        }

        // Correlation: if this bind answers a create we forwarded, resolve it
        // so the origin peer learns their request succeeded.
        if (seq)
        {
            auto pf = seq in pending_forwards;
            if (pf && pf.kind == PendingKind.create)
            {
                SyncPeer origin = pf.origin;
                uint origin_seq = pf.origin_seq;
                pending_forwards.remove(seq);
                // Origin likely doesn't yet know this object - introduce it first.
                encoder_for(origin._encoder).encode_add_name(origin, proxy);
                bind_to_peer(origin, proxy, origin_seq);
            }
        }

        // Hub-of-hubs: tell our other subscribers about this newly-materialized
        // proxy. add_name first (they may not know it), then bind to any
        // whose subscription patterns match.
        each_running_peer((SyncPeer p) {
            if (p is from || !p.remote_ready)
                return;
            encoder_for(p._encoder).encode_add_name(p, proxy);
            foreach (ref pat; p._subscriptions[])
            {
                if (pattern_matches(pat[], proxy))
                {
                    bind_to_peer(p, proxy);
                    break;
                }
            }
        });
    }

    void destroy_proxy(SyncPeer from, BaseObject proxy, SyncPeer origin = null, uint origin_seq = 0)
    {
        from._authoritative.remove_first(proxy);
        authority.remove(proxy.id);

        // Notifications can synchronously detach either owner; neither may retire this proxy again.
        if (origin)
        {
            if (find_sync_slot(proxy, origin) != sync_slot_none)
                unbind_from_peer(origin, proxy, origin_seq);
            else
                encoder_for(origin._encoder).encode_unbind(origin, proxy.id, origin_seq);
        }
        fan_out_unbind(proxy, null, 0, from);
        proxy.destroy();
    }

    void inbound_unbind(SyncPeer from, CID target, uint seq)
    {
        BaseObject proxy = get_item(target);
        if (!proxy)
        {
            warn_unknown_cid(from, "unbind from '", target);
            return;
        }
        auto pp = target in authority;
        if (!pp || *pp !is from)
        {
            log.warning("unbind from '", from.name[], "' for '", proxy.name[], "' which they don't own");
            return;
        }

        SyncPeer origin;
        uint origin_seq;
        if (seq)
        {
            auto pf = seq in pending_forwards;
            if (pf && pf.kind == PendingKind.destroy)
            {
                origin = pf.origin;
                origin_seq = pf.origin_seq;
                pending_forwards.remove(seq);
            }
        }
        destroy_proxy(from, proxy, origin, origin_seq);
    }

    void inbound_create(SyncPeer from, const(char)[] type, NamedArgument[] props, uint seq)
    {
        auto rt = type in g_app.types;
        if (!rt)
        {
            encoder_for(from._encoder).encode_error(from, seq, "unknown type");
            return;
        }
        const(CollectionTypeInfo)* ti = rt.type_info;
        if (ti.is_abstract)
        {
            encoder_for(from._encoder).encode_error(from, seq, "abstract type");
            return;
        }

        // Extract "name" from props; the remaining args drive property setters.
        // BaseCollection.create asserts that named_args doesn't contain "name".
        const(char)[] name;
        Array!NamedArgument other_args;
        foreach (ref arg; props)
        {
            if (arg.name[] == "name")
                name = arg.value.asString();
            else
                other_args ~= arg;
        }
        if (name.length == 0)
        {
            encoder_for(from._encoder).encode_error(from, seq, "missing name");
            return;
        }

        // Atomic construct-and-validate: if any setter fails, coll.create frees
        // the object before add() - nothing ever observes a broken instance.
        BaseCollection coll = BaseCollection(ti);
        BaseObject obj = coll.create(name, ObjectFlags.none, other_args[]);
        if (!obj)
        {
            encoder_for(from._encoder).encode_error(from, seq, "create failed");
            return;
        }

        // Bind the requester with correlation seq. If on_object_created's
        // subscription match already bound them, bind_to_peer(seq != 0) still
        // emits the correlation frame without double-inserting into _bound.
        bind_to_peer(from, obj, seq);
    }

    void inbound_destroy(SyncPeer from, CID target, uint seq)
    {
        BaseObject obj = get_item(target);
        if (!obj)
        {
            if (seq)
                encoder_for(from._encoder).encode_error(from, seq, "unknown target");
            return;
        }

        auto pp = target in authority;
        if (pp)
        {
            // Proxy: forward to the authoritative peer. The unbind arriving
            // back (correlated by local_seq) resolves the correlation and
            // drives our proxy teardown.
            SyncPeer auth = *pp;
            uint local_seq = alloc_seq();
            pending_forwards[local_seq] = PendingForward(from, seq, PendingKind.destroy, auth);
            encoder_for(auth._encoder).encode_destroy(auth, target, local_seq);
            return;
        }

        // Authoritative: fan out unbind to bound peers first - requester gets
        // `seq` for correlation, others get seq=0. Then destroy locally.
        // on_object_state(destroyed) will still fire fan_out_unbind, but
        // _bound is already drained so it's a no-op.
        fan_out_unbind(obj, from, seq);
        obj.destroy();
    }

    void inbound_state(SyncPeer from, CID target, StateSignal sig)
    {
        // Only online/offline travel on the wire; destroyed is communicated
        // via unbind (see inbound_unbind).
        assert(sig != StateSignal.destroyed, "inbound_state: destroyed is never sent on the wire");

        BaseObject proxy = get_item(target);
        if (!proxy)
        {
            warn_unknown_cid(from, "state from '", target);
            return;
        }

        if (auto ao = dyn_cast!ActiveObject(proxy))
            ao.set_remote_state(sig);

        // Fan out to our bound peers (hub-of-hubs).
        each_running_peer((SyncPeer p) {
            if (p is from)
                return;
            foreach (bound; p._bound[])
            {
                if (bound is proxy)
                {
                    encoder_for(p._encoder).encode_state(p, target, sig);
                    break;
                }
            }
        });
    }

    // Inbound: property sync

    void inbound_set(SyncPeer from, CID target, const(char)[] prop, ref const Variant value, uint seq)
    {
        BaseObject obj = get_item(target);
        if (!obj)
        {
            warn_unknown_cid(from, "set from '", target);
            if (seq)
                encoder_for(from._encoder).encode_error(from, seq, "unknown target");
            return;
        }

        auto pp = target in authority;
        if (pp && *pp is from)
        {
            // Authority is pushing state to us (our proxy). Apply locally,
            // resolve any pending forward correlation, then fan out to our
            // other bound peers (hub-of-hubs).
            Variant v = value;
            auto r = obj.set(prop, v);
            if (r.failed)
            {
                log.warning("proxy set failed for '", obj.name[], ".", prop, "': ", r.message);
                return;
            }

            size_t prop_idx;
            if (!obj.properties().find(prop, prop_idx))
                return;

            SyncPeer correlate = null;
            uint corr_seq = 0;
            if (seq)
            {
                auto pf = seq in pending_forwards;
                if (pf && pf.kind == PendingKind.set)
                {
                    correlate = pf.origin;
                    corr_seq = pf.origin_seq;
                    pending_forwards.remove(seq);
                }
            }
            echo_set(obj, prop_idx, correlate, corr_seq, from);
            return;
        }

        if (pp)
        {
            // Proxy owned by a different peer - forward to the authority.
            SyncPeer auth = *pp;
            uint local_seq = alloc_seq();
            pending_forwards[local_seq] = PendingForward(from, seq, PendingKind.set, auth);
            encoder_for(auth._encoder).encode_set(auth, target, prop, value, local_seq);
            return;
        }

        // Authoritative: apply, then echo to all bound peers.
        Variant v = value;
        auto r = obj.set(prop, v);
        if (r.failed)
        {
            if (seq)
                encoder_for(from._encoder).encode_error(from, seq, r.message);
            return;
        }

        size_t prop_idx;
        if (!obj.properties().find(prop, prop_idx))
            return;
        echo_set(obj, prop_idx, from, seq);
    }

    void inbound_reset(SyncPeer from, CID target, const(char)[] prop, uint seq)
    {
        BaseObject obj = get_item(target);
        if (!obj)
        {
            warn_unknown_cid(from, "reset from '", target);
            if (seq)
                encoder_for(from._encoder).encode_error(from, seq, "unknown target");
            return;
        }

        auto pp = target in authority;
        if (pp && *pp is from)
        {
            // Authority pushing a reset. Apply, resolve pending correlation,
            // fan out to our other bound peers.
            obj.reset(prop);

            size_t prop_idx;
            if (!obj.properties().find(prop, prop_idx))
                return;

            SyncPeer correlate = null;
            uint corr_seq = 0;
            if (seq)
            {
                auto pf = seq in pending_forwards;
                if (pf && pf.kind == PendingKind.reset)
                {
                    correlate = pf.origin;
                    corr_seq = pf.origin_seq;
                    pending_forwards.remove(seq);
                }
            }
            echo_reset(obj, prop_idx, prop, correlate, corr_seq, from);
            return;
        }

        if (pp)
        {
            // Proxy of another peer - forward to authority.
            SyncPeer auth = *pp;
            uint local_seq = alloc_seq();
            pending_forwards[local_seq] = PendingForward(from, seq, PendingKind.reset, auth);
            encoder_for(auth._encoder).encode_reset(auth, target, prop, local_seq);
            return;
        }

        // Authoritative: reset, then fan out reset to all bound peers.
        obj.reset(prop);

        size_t prop_idx;
        if (!obj.properties().find(prop, prop_idx))
            return;

        echo_reset(obj, prop_idx, prop, from, seq);
    }

    // Inbound: log streaming

    void inbound_log_sub(SyncPeer from, Severity max_severity, bool off, const(char)[] tag)
    {
        from.set_log_sub(max_severity, off, tag);
    }

    void inbound_log(SyncPeer from, const(char)[] line)
    {
        LogMessage msg;
        if (!parse_syslog(line, msg))
        {
            log.warning("malformed log frame from '", from.name[], "'");
            return;
        }
        // Arrival identity, not hostname, prevents a relayed record echoing to
        // the peer it came from.
        get_module!LogModule.source(cast(void*)from);
        write_log(msg);
        get_module!LogModule.source(null);
    }

    uint request_capture(SyncPeer peer, const(char)[] iface, PacketType type, PacketDirection direction, CaptureFrameHandler frame_handler, CaptureStatusHandler status_handler)
    {
        if (!peer || !peer.running || !peer.capture_supported || !(peer._remote_caps & SyncCaps.capture) || frame_handler is null)
            return 0;
        uint id = alloc_seq();
        pending_captures[id] = PendingCapture(peer, frame_handler, status_handler);
        encoder_for(peer._encoder).encode_capture_sub(peer, id, iface, type, direction, false);
        return (id in pending_captures) ? id : 0;
    }

    void cancel_capture(uint id)
    {
        PendingCapture* pending = id in pending_captures;
        if (!pending)
            return;
        SyncPeer peer = pending.peer;
        pending_captures.remove(id);
        if (peer && peer.running)
            encoder_for(peer._encoder).encode_capture_sub(peer, id, null, PacketType.unknown, PacketDirection.both, true);
    }

    void inbound_capture_sub(SyncPeer from, uint id, const(char)[] iface, PacketType type, PacketDirection direction, bool off)
    {
        if (!id || !from.capture_supported || !(from._remote_caps & SyncCaps.capture))
            return;
        PacketFilter filter = PacketFilter(type, direction);
        const(char)[] error = from.set_capture_sub(id, iface, filter, off);
        encoder_for(from._encoder).encode_capture_status(from, id, error);
    }

    void inbound_capture_status(SyncPeer from, uint id, const(char)[] error)
    {
        PendingCapture* pending = id in pending_captures;
        if (!pending || pending.peer !is from)
            return;
        auto handler = pending.status_handler;
        if (error.length)
            pending_captures.remove(id);
        if (handler)
            handler(id, from, error);
    }

    void inbound_capture_text(SyncPeer from, uint id, const(char)[] iface, PacketDirection direction, ulong elapsed_us, PacketType type, const(char)[] header, const(ubyte)[] payload)
    {
        PendingCapture* pending = id in pending_captures;
        if (!pending || pending.peer !is from)
            return;
        pending.frame_handler(id, from, iface, direction, elapsed_us, type, header, payload);
    }

    // Inbound: commands, errors, enums, subscriptions

    void inbound_cmd(SyncPeer from, uint seq, const(char)[] text)
    {
        // output frames are addressed by the command's seq, and a console stream has none at 0
        if (!seq)
        {
            encoder_for(from._encoder).encode_error(from, seq, "cmd needs a nonzero seq");
            return;
        }
        auto streams = Collection!SyncConsoleStream();
        SyncConsoleStream stream = streams.create(streams.generate_name("sync-cmd"), ObjectFlags.dynamic, NamedArgument("peer", from), NamedArgument("sequence", seq));
        if (!stream)
        {
            encoder_for(from._encoder).encode_error(from, seq, "no console stream");
            return;
        }
        ProducerSession session = g_app.console.createSession!ProducerSession();
        InboundCmd* cmd = alloc!InboundCmd(seq, session, stream);
        cmd.command = g_app.console.execute(session, text, cmd.result);
        session.ready = &cmd.wake;
        stream.tx_handler(&session.produce);
        from._commands ~= cmd;
    }

    void inbound_suggest(SyncPeer from, uint seq, const(char)[] text)
    {
        Array!String suggestions = g_app.console.suggest(text, g_app.console.root);
        MutableString!0 completed = g_app.console.complete(text, g_app.console.root);
        encoder_for(from._encoder).encode_suggestions(from, seq, suggestions[], completed[]);
    }

    void inbound_console(SyncPeer from, uint seq, SyncConsoleEvent event, const(char)[] data, SyncConsoleTerminal terminal)
    {
        if (!seq)
            return;
        final switch (event)
        {
            case SyncConsoleEvent.open:
            {
                SyncEncoder encoder = encoder_for(from._encoder);
                if (from._console_session)
                {
                    encoder.encode_console(from, seq, SyncConsoleEvent.output, "console already open\r\n");
                    encoder.encode_console(from, seq, SyncConsoleEvent.closed);
                    return;
                }

                auto streams = Collection!SyncConsoleStream();
                const(char)[] name = streams.generate_name("sync-console");
                enum flags = cast(ObjectFlags)(ObjectFlags.dynamic | ObjectFlags.temporary);
                SyncConsoleStream stream = streams.create(name, flags, NamedArgument("peer", from), NamedArgument("sequence", seq));
                if (!stream)
                {
                    encoder.encode_console(from, seq, SyncConsoleEvent.closed);
                    return;
                }
                stream.set_terminal_state(terminal);
                stream.terminal_channel().pending_events = TerminalEvents.none;

                Session session = g_app.console.createSession!Session(stream);
                if (!session)
                {
                    stream.destroy();
                    encoder.encode_console(from, seq, SyncConsoleEvent.closed);
                    return;
                }
                from._console_session = session;
                from._console_seq = seq;
                session.show_prompt(true);
                break;
            }
            case SyncConsoleEvent.input:
            {
                if (!from._console_session || from._console_seq != seq)
                    return;
                SyncConsoleStream stream = dyn_cast!SyncConsoleStream(from._console_session.stream);
                if (stream)
                    stream.receive_input(data);
                break;
            }
            case SyncConsoleEvent.output:
            {
                PendingSyncConsole* pending = seq in pending_sync_consoles;
                if (pending && pending.peer is from)
                    pending.handler(seq, data, false);
                break;
            }
            case SyncConsoleEvent.terminal:
            {
                if (!from._console_session || from._console_seq != seq)
                    return;
                SyncConsoleStream stream = dyn_cast!SyncConsoleStream(from._console_session.stream);
                if (stream)
                    stream.set_terminal_state(terminal);
                break;
            }
            case SyncConsoleEvent.close:
            {
                if (!from._console_session || from._console_seq != seq)
                    return;
                SyncConsoleStream stream = dyn_cast!SyncConsoleStream(from._console_session.stream);
                if (stream)
                    stream.close_from_peer();
                g_app.console.destroy_session(from._console_session);
                break;
            }
            case SyncConsoleEvent.closed:
            {
                PendingSyncConsole* pending = seq in pending_sync_consoles;
                if (!pending || pending.peer !is from)
                    return;
                PendingSyncConsole request = *pending;
                pending_sync_consoles.remove(seq);
                request.handler(seq, null, true);
                break;
            }
        }
    }

    void inbound_result(SyncPeer from, uint seq, ref const Variant v, const(char)[] out_text)
    {
        auto pf = seq in pending_forwards;
        if (!pf)
        {
            log.warning("result from '", from.name[], "' for unknown seq=", seq);
            return;
        }
        encoder_for(pf.origin._encoder).encode_result(pf.origin, pf.origin_seq, v, out_text);
        pending_forwards.remove(seq);
    }

    void inbound_error(SyncPeer from, uint seq, const(char)[] text)
    {
        auto pf = seq in pending_forwards;
        if (!pf)
        {
            log.warning("error from '", from.name[], "' for unknown seq=", seq, ": ", text);
            return;
        }
        encoder_for(pf.origin._encoder).encode_error(pf.origin, pf.origin_seq, text);
        pending_forwards.remove(seq);
    }

    void inbound_sub(SyncPeer from, String pattern)
    {
        foreach (ref p; from._subscriptions[])
            if (p[] == pattern[])
                return;   // dedup
        from._subscriptions ~= pattern.move;
        from._bind_table = 0;
        from._bind_slot = 1;
        from._binding = true;
        from.arm_tx();
    }

    void inbound_unsub(SyncPeer from, const(char)[] pattern)
    {
        bool removed = false;
        foreach (i, ref p; from._subscriptions[])
        {
            if (p[] == pattern)
            {
                from._subscriptions.remove(i);
                removed = true;
                break;
            }
        }
        if (!removed)
            return;
        from._unbind_cursor = cast(uint)from._bound.length;
        from.arm_tx();
    }

    // Inbound: model plane

    void inbound_identity(SyncPeer from, const(char)[] host, const(char)[] cluster)
    {
        if (from._remote_cluster[] != cluster)
            from._remote_cluster = cluster.make_string();
        log.info("peer '", from.name[], "' is host '", host, "'", cluster.length ? " in cluster '" : "", cluster, cluster.length ? "'" : "");
    }

    void inbound_ready(SyncPeer from, uint gen)
    {
        if (!from.remote_ready && from.send_ok(gen))
        {
            from.remote_ready = true;
            from.arm_tx();
        }
    }

    void inbound_hello(SyncPeer from, ubyte caps, uint max_message, ulong node_id = 0, PeerRole role = PeerRole.none, const(ubyte)[] nonce = null, uint segment = 0)
    {
        import urt.conv : format_uint;

        if ((segment && segment < SyncPeer.min_segment) || (max_message && max_message < SyncPeer.min_segment))
        {
            log.warning("peer '", from.name[], "' advertised a limit below ", SyncPeer.min_segment, " bytes; restarting session");
            from.restart();
            return;
        }
        from._remote_caps = caps;
        from._remote_max_message = max_message;
        from._remote_segment = segment;
        from._remote_node_id = node_id;
        from._remote_role = role;
        if (nonce.length == from._remote_nonce.length)
        {
            from._remote_nonce[] = nonce[];
            from._remote_nonce_set = true;
        }

        char[16] nid = void;
        if (node_id)
            format_uint(node_id, nid[], 16, 16, '0');
        log.info("hello from '", from.name[], "' caps=", caps, node_id ? " node=" : "", node_id ? nid[] : "");

        // a node's newest session supersedes any older one it re-dialled away from
        if (node_id)
        {
            Array!SyncPeer superseded;
            collect_superseded(peers[], from, node_id, superseded);
            foreach (p; superseded[])
            {
                if (p.flags & ObjectFlags.dynamic)
                {
                    // disable, not destroy: teardown runs from the state machine next tick,
                    // and destruction stays with the object's owner (listener sweep, operator)
                    log.info("session '", p.name[], "' superseded by '", from.name[], "' for node ", nid[]);
                    p.disabled(true);
                }
                else
                    log.warning("peer '", p.name[], "' also carries node ", nid[], "; configured peers are not superseded");
            }
        }

        if (from.claim)
            get_module!SyncPeeringModule.claim_sibling(from, getTime());
        from.arm_tx();
    }

    void inbound_claim(SyncPeer from, uint seq, const(char)[] cluster, uint priority, const(char)[] auth, const(char)[] key)
    {
        get_module!SyncPeeringModule.handle_claim(from, seq, cluster, priority, auth, key);
    }

    // each live session holds a position per armed node; bound how many a node serves
    version (Tiny) enum max_live_peers = 4; else enum max_live_peers = 32;
    static assert(max_live_peers <= 127, "an element counts its armed peers in seven bits");

    uint live_peers()
    {
        uint n = 0;
        foreach (p; peers[])
        {
            if (!p._model_subs.empty)
                ++n;
        }
        return n;
    }

    void inbound_model_sub(SyncPeer from, uint seq, const(char[])[] patterns, bool once, ulong from_ms = 0, ulong to_ms = 0, uint points = 0)
    {
        import urt.time : getSysTime, unix_time_ns;

        SyncEncoder enc = encoder_for(from._encoder);
        if (from_ms && !to_ms)
            to_ms = unix_time_ns(getSysTime()) / 1_000_000;
        if (to_ms < from_ms)
        {
            enc.encode_err(from, seq, "bad_value", "range ends before it starts");
            return;
        }

        Array!(const(char)[]) to_arm;
        Array!(SyncPeer.PendingSub) staged;
        foreach (pat; patterns)
        {
            Address a = Address.parse(pat);
            if (!a.valid)
            {
                enc.encode_err(from, seq, "bad_value", "bad pattern");
                return;
            }

            if (!once)
            {
                bool armed = false;
                foreach (ref p; from._model_subs[])
                {
                    if (p[] == pat)
                    {
                        armed = true;
                        break;
                    }
                }
                foreach (ref p; to_arm[])
                {
                    if (p[] == pat)
                    {
                        armed = true;
                        break;
                    }
                }
                if (!armed)
                    to_arm ~= pat;
            }

            if (!wildcard_match(a.ns, "device"))
                continue;   // only the device namespace is served so far
            SyncPeer.PendingSub req;
            req.pattern = a.subject.make_string();
            req.from_ms = from_ms;
            req.to_ms = to_ms;
            req.seq = seq;
            req.points = from_ms ? points : 0;
            req.arm = !once;
            staged ~= req.move;
        }

        if (from._pending_subs.length + staged.length > SyncPeer.max_pending_subs)
        {
            enc.encode_err(from, seq, "busy", "too many model subs in flight");
            return;
        }
        if (!to_arm.empty && from._model_subs.empty && live_peers() >= max_live_peers)
        {
            enc.encode_err(from, seq, "busy", "too many live subscribers");
            return;
        }

        foreach (pat; to_arm[])
            from._model_subs ~= pat.make_string();

        if (staged.empty)
        {
            enc.encode_res(from, seq);
            return;
        }
        foreach (ref req; staged[])
            from._pending_subs ~= req.move;
        from.arm_tx();
    }

    void inbound_model_unsub(SyncPeer from, const(char[])[] patterns)
    {
        bool removed = false;
        foreach (pat; patterns)
        {
            foreach (i, ref p; from._model_subs[])
            {
                if (p[] == pat)
                {
                    from._model_subs.remove(i);
                    removed = true;
                    break;
                }
            }
        }
        if (removed)
        {
            // a queued walk of a withdrawn pattern still introduces and replies, but must not arm
            foreach (ref req; from._pending_subs[])
            {
                if (!req.arm)
                    continue;
                bool held = false;
                foreach (ref p; from._model_subs[])
                {
                    if (Address.parse(p[]).subject == req.pattern[])
                    {
                        held = true;
                        break;
                    }
                }
                req.arm = held;
            }
            from._rescan_cursor = 0;
            rebuild_live_nodes(from);
        }
    }

    void inbound_type_format(SyncPeer from, uint ft, ref const WireFormat wf)
    {
        import urt.si.unit : ScaledUnit;
        import manager.sample : find_enum_info;

        if (ft in from._ft_recv)
        {
            log.warning("peer '", from.name[], "' re-interned ft ", ft);
            return;
        }

        // Every seen ft is interned or tombstoned before dependent adds arrive.
        FormatId reg = FormatId.invalid;
        scope(exit) from._ft_recv.insert(ft, reg);

        ValueType vt;
        const(char)[] user_name;
        if (!value_type_from_wire(wf.type, vt, user_name))
        {
            log.warning("type frame with unknown value type '", wf.type, "'");
            return;
        }
        const(SeriesKind)* kind = enum_from_key!SeriesKind(wf.series);
        if (!kind)
        {
            log.warning("type frame with unknown series kind '", wf.series, "'");
            return;
        }

        DataFormat f;
        if (vt == ValueType.user)
        {
            import urt.typereg : find_type_by_name, TypeDetails;

            if (wf.enum_name.length || wf.unit.length)
            {
                log.warning("user type frame carrying a unit or enum - malformed");
                return;
            }
            immutable(TypeDetails)* td = find_type_by_name(user_name);
            if (!td)
            {
                if (from.first_sighting(user_name))
                    log.warning("format cites user type '", user_name, "', which this node lacks");
                return;
            }
            if (td.variant is null || !td.text_round_trip)
            {
                if (from.first_sighting(user_name))
                    log.warning("format cites user type '", user_name, "', which cannot cross a text wire");
                return;
            }
            f = DataFormat(vt, *kind, td);
        }
        else if (wf.enum_name.length)
        {
            const(VoidEnumInfo)* ei = find_enum_info(wf.enum_name);
            if (!ei)
            {
                log.warning("format cites unknown enum '", wf.enum_name, "'");
                return;
            }
            f = DataFormat(vt, *kind, ei);
        }
        else if (wf.unit.length)
        {
            ScaledUnit su;
            float pre_scale;
            if (su.parse_unit(wf.unit, pre_scale) <= 0)
            {
                log.warning("format with unparsable unit '", wf.unit, "'");
                return;
            }
            f = DataFormat(vt, *kind, su);
        }
        else
            f = DataFormat(vt, *kind);
        f.count = wf.count;
        f.rate = wf.rate;
        if (!f.stride_fits)
        {
            log.warning("format record stride exceeds 255 bytes");
            return;
        }
        if (vt == ValueType.user && !f.is_scalar)
        {
            if (from.first_sighting(user_name))
                log.warning("format cites a wide or vector user type, which has no decode path");
            return;
        }

        if (f.is_scalar && (!wf.min.isNull || !wf.max.isNull || !wf.step.isNull))
        {
            import manager.sample : register_constraint;

            Constraint c;
            void take(ref const Variant v, ref Scalar slot, Constraint.Has bit)
            {
                if (v.isNull)
                    return;
                Scalar s;
                if (unbox_scalar(v, f, s))
                {
                    slot = s;
                    c.has |= bit;
                }
                else
                    log.warning("format constraint value out of range for its own type");
            }
            take(wf.min, c.min, Constraint.Has.min);
            take(wf.max, c.max, Constraint.Has.max);
            take(wf.step, c.step, Constraint.Has.step);
            if (c.has)
                f.constraint = register_constraint(c);
        }

        reg = register_format(f);
    }

    void inbound_type_enum(SyncPeer from, const(char)[] name, ref Variant members)
    {
        import manager.sample : register_enum_info;

        if (!members.isObject)
        {
            log.warning("enum type frame without members");
            return;
        }
        Array!(const(char)[]) keys;
        Array!long values;
        foreach (k, ref v; members)
        {
            keys ~= k;
            values ~= v.asLong();
        }
        register_enum_info(name, make_enum_info(name, keys[], values[]));
    }

    void inbound_model_add(SyncPeer from, SyncHandle handle, const(char)[] path, const(char)[] node_class, const(char)[] templates, uint ft, const(char)[] access, ulong peer_id)
    {
        // Shape only: it names no node, so it never consumes a handle.
        if (node_class[] == "component")
        {
            materialise_component(path, templates, peer_id);
            return;
        }
        if (!from.adoptable(handle))
        {
            warn_unusable_handle(from, "add from '", handle);
            return;
        }
        // Failed materialisation must still advance the announced handle high-water.
        from.adopt(handle, materialise_add(from, path, node_class, templates, ft, access, peer_id));
    }

    EID materialise_add(SyncPeer from, const(char)[] path, const(char)[] node_class, const(char)[] templates, uint ft, const(char)[] access, ulong peer_id)
    {
        Address a = Address.parse(path);
        if (!a.valid || a.ns[] != "device")
        {
            log.warning("add with unsupported path '", path, "'");
            return EID.invalid;
        }
        const(char)[] rest = a.subject;
        const(char)[] dev_id = rest.split!'.';

        Device dev = find_or_create_device(dev_id, peer_id);
        if (!dev)
            return EID.invalid;

        if (node_class[] == "device")
        {
            if (templates.length)
            {
                DeviceBuilder builder = dev.edit();
                apply_path_templates(builder, null, templates);
                builder.commit();
            }
            return EID(dev.cid);
        }
        if (node_class[] != "element" || rest.empty)
        {
            log.warning("add with unsupported class '", node_class, "' at '", path, "'");
            return EID.invalid;
        }
        FormatId* pf = ft in from._ft_recv;
        if (!pf)
        {
            log.warning("add cites unknown ft ", ft);
            return EID.invalid;
        }
        if (!(*pf).valid)
        {
            log.debug_("add for declined ft ", ft, " at '", path, "'");
            return EID.invalid;
        }
        Element* e = dev.find_element(rest);
        DeviceBuilder builder = dev.edit();
        apply_path_templates(builder, component_path(rest), templates);
        if (e && e.format.valid)
        {
            if (e.format != *pf && !value_compatible(*format_info(*pf), *e.data_format))
            {
                log.warning("add for '", path, "' conflicts with the existing element's format - skipped");
                builder.commit();
                return EID.invalid;
            }
        }
        else
        {
            e = builder.element(rest, *pf);
            if (!e)
            {
                builder.commit();
                return EID.invalid;
            }
            if (e.data_format.kind == SeriesKind.point && !e.has_history)
            {
                // a mirror event log retains the same window the authority's default gives
                e.retention(256, 16_384);
                e.retention(3600.seconds);
            }
        }
        builder.commit();
        Access remote_access = Access.read;
        if (access.length)
        {
            if (const(Access)* acc = enum_from_key!Access(access))
                remote_access = *acc;
        }
        EID eid = e.ensure_eid();
        from.attach_model_element(dev, e, remote_access);
        update_pin(e, eid);

        if (remote_access & Access.write)
            e.subscribe(&on_mirror_write);
        return eid;
    }

    // Element write. `res {seq, value}` carries the applied value; any further
    // consequence flows back through the ordinary feed.
    void inbound_model_set(SyncPeer from, uint seq, SyncHandle handle, const(char)[] path, Variant* value, bool reset)
    {
        SyncEncoder enc = encoder_for(from._encoder);
        Element* e;
        if (path.length)
        {
            Address a = Address.parse(path);
            if (!a.valid || a.ns[] != "device")
            {
                enc.encode_err(from, seq, "unknown_path", path);
                return;
            }
            e = g_app.find_element(a.subject);
        }
        else
            e = resolve_element(from.node_of(handle));
        if (!e)
        {
            enc.encode_err(from, seq, path.length ? "unknown_path" : "unknown_handle", path);
            return;
        }
        if (reset)
        {
            enc.encode_err(from, seq, "unsupported", "elements have no reset");
            return;
        }

        if (!(e.access & Access.write))
        {
            enc.encode_err(from, seq, "access_denied", "read-only element");
            return;
        }
        if (!value || value.isNull)
        {
            enc.encode_err(from, seq, "bad_value", "set requires a value");
            return;
        }

        bool local_writer;
        SyncPeer writer = remote_writer(e, from, local_writer);
        if (!local_writer)
        {
            if (!writer)
            {
                enc.encode_err(from, seq, "not_authoritative", "no writable provider");
                return;
            }
            uint local_seq = alloc_seq();
            pending_forwards[local_seq] = PendingForward(from, seq, PendingKind.model_set, writer);
            encoder_for(writer._encoder).encode_model_set(writer, local_seq, writer.handle_of(e.ensure_eid()), *value);
            return;
        }
        if (const(char)[] error = e.try_set(*value))
        {
            enc.encode_err(from, seq, "bad_value", error);
            return;
        }
        Variant applied = e.value;
        enc.encode_res(from, seq, applied);
    }

    // a handle that doesn't resolve is dead: its node failed to materialise or is gone
    void inbound_val(SyncPeer from, SyncHandle handle, ref Variant value, ulong t_ms)
    {
        EID node = from.node_of(handle);
        Element* e = resolve_element(node);
        if (!e)
        {
            log.debug_("val for dead handle ", handle);
            return;
        }
        merge_remote_value(e, value, t_ms, &on_mirror_write);
    }

    void inbound_res(SyncPeer from, uint seq, Variant* value)
    {
        if (PendingForward* forward = seq in pending_forwards)
        {
            if (forward.kind == PendingKind.local_set && forward.dest is from)
            {
                pending_forwards.remove(seq);
                return;
            }
            if (forward.kind == PendingKind.model_set && forward.dest is from)
            {
                SyncEncoder enc = encoder_for(forward.origin._encoder);
                if (value)
                    enc.encode_res(forward.origin, forward.origin_seq, *value);
                else
                    enc.encode_res(forward.origin, forward.origin_seq);
                pending_forwards.remove(seq);
                return;
            }
        }
        if (get_module!SyncPeeringModule.claim_response(from, seq, true, null, null))
            return;
        log.info("model burst complete from '", from.name[], "' seq=", seq);
    }

    void inbound_err(SyncPeer from, uint seq, const(char)[] code, const(char)[] text)
    {
        if (PendingForward* forward = seq in pending_forwards)
        {
            if (forward.kind == PendingKind.local_set && forward.dest is from)
            {
                log.warning("write to '", from.name[], "' refused: ", code, " (", text, ")");
                pending_forwards.remove(seq);
                return;
            }
            if (forward.kind == PendingKind.model_set && forward.dest is from)
            {
                encoder_for(forward.origin._encoder).encode_err(forward.origin, forward.origin_seq, code, text);
                pending_forwards.remove(seq);
                return;
            }
        }
        if (get_module!SyncPeeringModule.claim_response(from, seq, false, code, text))
            return;
        log.warning("err from '", from.name[], "' seq=", seq, " code=", code, ": ", text);
    }

    void inbound_enum_req(SyncPeer from, const(char)[] type_name, uint seq)
    {
        import manager.sample : find_enum_info;
        const(VoidEnumInfo)* e = find_enum_info(type_name);
        if (!e)
        {
            encoder_for(from._encoder).encode_error(from, seq, "unknown enum");
            return;
        }

        Variant members;
        foreach (i; 0 .. e.count)
        {
            const(char)[] key = e.key_by_decl_index(i);
            members.insert(key, e.value_for(key));
        }
        encoder_for(from._encoder).encode_enum(from, type_name, members, seq);
    }

    void inbound_enum(SyncPeer from, const(char)[] type_name, ref const Variant members, uint seq)
    {
        // TODO: resolve pending_forwards[seq] for PendingKind.enum_req (outbound
        // enum requests aren't yet wired - no callback mechanism on this side).
        log.info("inbound enum '", type_name, "' from '", from.name[], "' seq=", seq);
    }

    // Inbound: time sync

    void inbound_time_req(SyncPeer from, uint seq)
    {
        if (!wall_time_set())
            return; // no authoritative time to serve yet; the remote will retry

        from._time_subordinate = true; // pulled from us -> wants our delta pushes
        ulong recv_ns = unixTimeNs(getSysTime());
        ulong xmit_ns = unixTimeNs(getSysTime());
        encoder_for(from._encoder).encode_time_resp(from, seq, recv_ns, xmit_ns, _timebase_version);
    }

    void inbound_time_resp(SyncPeer from, uint seq, ulong recv_ns, ulong xmit_ns, uint ver)
    {
        if (!from._time_authority)
        {
            log.warning("time_resp from non-authority '", from.name[], "'");
            return;
        }
        if (from._time_seq == 0 || seq != from._time_seq)
            return; // unsolicited or stale

        MonoTime t4 = getTime();

        // Subtract the authority's processing (xmit - recv) from the round trip,
        // halve for one-way, anchor to its transmit timestamp (xmit).
        long t2 = cast(long)recv_ns, t3 = cast(long)xmit_ns;
        long rtt = (t4 - from._time_t1).as!"nsecs";
        long corrected = t3 + (rtt - (t3 - t2)) / 2;
        from._time_seq = 0;
        from._last_authority_version = ver;
        from._next_time_poll = t4 + time_poll_interval;

        set_utc_time(cast(ulong)corrected); // on_clock_step fans the resulting step to our subordinates
        log.info("clock synced from authority '", from.name[], "'");
    }

    void inbound_time_push(SyncPeer from, uint ver, long delta_ns)
    {
        if (!from._time_authority)
        {
            log.warning("time_push from non-authority '", from.name[], "'");
            return;
        }
        if (!wall_time_set() || ver > from._last_authority_version + 1)
        {
            // Never established, or we missed a correction: re-establish by pull.
            send_time_req(from);
            return;
        }
        if (ver <= from._last_authority_version)
            return; // already accounted for (e.g. via a pull)

        from._last_authority_version = ver;
        _applying_push = from;
        adjust_utc_time(delta_ns); // on_clock_step chains it to our own subordinates
        _applying_push = null;
    }

    void on_clock_step(long delta_ns)
    {
        if (delta_ns == 0)
            return;
        ++_timebase_version;
        each_running_peer((SyncPeer p) {
            if (!p._time_subordinate || p is _applying_push)
                return;
            encoder_for(p._encoder).encode_time_push(p, _timebase_version, delta_ns);
        });
    }

    void poll_time_authorities()
    {
        MonoTime now = getTime();
        each_running_peer((SyncPeer p) {
            if (!p._time_authority)
                return;
            if (p._time_seq != 0)
            {
                if (now - p._time_t1 > time_response_timeout)
                {
                    p._time_seq = 0;
                    p._next_time_poll = now + time_retry_interval;
                }
                return;
            }
            if (now >= p._next_time_poll)
                send_time_req(p);
        });
    }

    void send_time_req(SyncPeer p)
    {
        p._time_seq = alloc_seq();
        p._time_t1 = getTime();
        encoder_for(p._encoder).encode_time_req(p, p._time_seq);
    }

    // Fan-out helpers (internal)

    void fan_out_add_name(BaseObject obj)
    {
        each_running_peer((SyncPeer p) {
            if (p.remote_ready)
                encoder_for(p._encoder).encode_add_name(p, obj);
        });
    }

    void fan_out_state(BaseObject obj, StateSignal sig)
    {
        // Only online/offline go on the wire. destroyed is communicated via
        // unbind (see fan_out_unbind) - the binding ending is what a subscriber
        // cares about, regardless of whether the upstream destroyed the object
        // or the peer just stopped tracking it.
        assert(sig != StateSignal.destroyed, "fan_out_state: destroyed is not sent on the wire");
        each_running_peer((SyncPeer p) {
            foreach (bound; p._bound[])
            {
                if (bound is obj)
                {
                    encoder_for(p._encoder).encode_state(p, obj.id, sig);
                    break;
                }
            }
        });
    }

    // Correlate the requester's unbind; suppress an echo to the authority that
    // already told us, while still ending every attached owner's local binding.
    void fan_out_unbind(BaseObject obj, SyncPeer correlate = null, uint corr_seq = 0, SyncPeer exclude = null)
    {
        for (size_t i = 0; i < peers.length; )
        {
            SyncPeer p = peers[i];
            if (find_sync_slot(obj, p) == sync_slot_none)
            {
                ++i;
                continue;
            }
            uint seq = p is correlate ? corr_seq : 0;
            unbind_from_peer(p, obj, seq, p.running && p !is exclude);
            i = 0;   // a refusal can detach this owner and any earlier peer
        }
    }

    // Fan a reset echo to every bound peer. Same correlate/exclude semantics
    // as echo_set.
    void echo_reset(BaseObject obj, size_t prop_index, const(char)[] prop_name, SyncPeer correlate, uint correlate_seq, SyncPeer exclude = null)
    {
        ulong mask = ulong(1) << prop_index;
        debug assert_reset_matches_init(obj, *obj.properties()[prop_index]);
        each_running_peer((SyncPeer p) {
            if (p is exclude)
                return;
            foreach (bound; p._bound[])
            {
                if (bound is obj)
                {
                    uint s = (p is correlate) ? correlate_seq : 0;
                    encoder_for(p._encoder).encode_reset(p, obj.id, prop_name, s);

                    ushort slot = find_sync_slot(obj, p);
                    if (slot != sync_slot_none)
                        sync_state(slot).props_dirty &= ~mask;
                    break;
                }
            }
        });
    }

    // Fan a set echo to every bound peer. `correlate` + `correlate_seq` go
    // to one peer for correlation; everyone else gets seq=0. `exclude` skips
    // a peer entirely - used on the hub-of-hubs path when the authority has
    // already told us and we must not echo back to them.
    void echo_set(BaseObject obj, size_t prop_index, SyncPeer correlate, uint correlate_seq, SyncPeer exclude = null)
    {
        ulong mask = ulong(1) << prop_index;
        each_running_peer((SyncPeer p) {
            if (p is exclude)
                return;
            foreach (bound; p._bound[])
            {
                if (bound is obj)
                {
                    uint s = (p is correlate) ? correlate_seq : 0;
                    encoder_for(p._encoder).encode_set(p, obj, prop_index, s);

                    // We just emitted to this peer - clear its dirty bit so
                    // tick_dirty doesn't re-emit.
                    ushort slot = find_sync_slot(obj, p);
                    if (slot != sync_slot_none)
                        sync_state(slot).props_dirty &= ~mask;
                    break;
                }
            }
        });
    }

    // Local object lifecycle hooks (registered in init)

    void on_object_lifecycle(BaseObject obj, ObjectLifecycleEvent event)
    {
        // Destruction fan-out (unbind) is handled via the state hook
        // (on_object_state) so the correlation seq can be threaded through;
        // here we only retire the dead object's session handles - the slots
        // must stop resolving, and they never rebind.
        if (event == ObjectLifecycleEvent.destroyed)
        {
            foreach (p; peers[])
                p.forget(obj);
            return;
        }
        if (event != ObjectLifecycleEvent.created)
            return;

        if (!obj._typeInfo.syncable)
            return;
        if (obj._is_remote)
            return;   // proxy creation is driven by inbound_add_name; don't re-broadcast.

        fan_out_add_name(obj);

        // Auto-bind to any peer whose active subscription patterns match.
        each_running_peer((SyncPeer p) {
            if (!p.remote_ready)
                return;
            foreach (ref pat; p._subscriptions[])
            {
                if (pattern_matches(pat[], obj))
                {
                    bind_to_peer(p, obj);
                    break;
                }
            }
        });
    }

    void on_object_state(ActiveObject obj, StateSignal sig)
    {
        if (!obj._typeInfo.syncable || obj._is_remote)
            return;

        if (sig == StateSignal.destroyed)
        {
            // Fan out unbind to bound peers. If inbound_destroy preempted this
            // fan-out (to pass a correlation seq to the requester), _bound is
            // already empty for this obj on each peer and fan_out_unbind is a
            // no-op.
            fan_out_unbind(obj);
        }
        else if (lifecycle_signal(sig))
            fan_out_state(obj, sig);
    }

    // Bind / unbind bookkeeping
    //
    // A peer "binding" to an object means: we've sent bind{} to the peer and
    // will echo future property changes. Backed by a per-peer sync_state slot
    // chained onto obj._sync_slot; encoders read that slot in tick_dirty.

    bool bind_to_peer(SyncPeer peer, BaseObject obj, uint seq = 0)
    {
        uint gen = peer.begin_burst();
        if (!peer.send_ok(gen))
            return false;   // condemned session; no bookkeeping may survive into its replacement

        bool already_bound = false;
        foreach (bound; peer._bound[])
            if (bound is obj) { already_bound = true; break; }

        if (!already_bound)
        {
            ushort slot = sync_state_alloc(peer);
            sync_state(slot).next = obj._sync_slot;
            obj._sync_slot = slot;
            peer._bound ~= obj;
        }

        // Emit if this is a fresh bind, or if `seq` carries a correlation ack
        // the requester is expecting. Already-bound + seq=0 collapses to a
        // no-op - used by the subscription auto-bind path which is idempotent.
        if (!already_bound || seq != 0)
        {
            SyncEncoder enc = encoder_for(peer._encoder);
            // a sub can arrive before attach_peer's registry walk (ws clients speak at accept
            // time), so the first cite introduces; the walk skips handles that already exist
            if (peer.handle_of(obj) == SyncPeer.invalid_handle)
            {
                enc.encode_add_name(peer, obj);
                if (!peer.send_ok(gen))
                    return false;
            }
            enc.encode_bind(peer, obj, seq);
        }
        return peer.send_ok(gen);
    }

    void unbind_from_peer(SyncPeer peer, BaseObject obj, uint seq = 0, bool notify = true)
    {
        foreach (i, bound; peer._bound[])
        {
            if (bound is obj)
            {
                peer._bound.remove(i);
                break;
            }
        }

        // Unlink this peer's slot from obj's _sync_slot chain.
        ushort target = sync_slot_none;
        if (obj._sync_slot != sync_slot_none &&
            sync_state(obj._sync_slot).channel is peer)
        {
            target = obj._sync_slot;
            obj._sync_slot = sync_state(target).next;
        }
        else
        {
            ushort prev = obj._sync_slot;
            while (prev != sync_slot_none)
            {
                ref prev_ss = sync_state(prev);
                if (prev_ss.next != sync_slot_none &&
                    sync_state(prev_ss.next).channel is peer)
                {
                    target = prev_ss.next;
                    prev_ss.next = sync_state(target).next;
                    break;
                }
                prev = prev_ss.next;
            }
        }
        if (target != sync_slot_none)
            sync_state_free(target);

        if (notify)
            encoder_for(peer._encoder).encode_unbind(peer, obj.id, seq);
    }

    // Walk obj's _sync_slot chain and return the slot owned by `peer`, or
    // sync_slot_none if not bound. O(peers_on_obj) - typically 1.
    ushort find_sync_slot(BaseObject obj, SyncPeer peer)
    {
        for (ushort slot = obj._sync_slot; slot != sync_slot_none; )
        {
            ref ss = sync_state(slot);
            if (ss.channel is peer)
                return slot;
            slot = ss.next;
        }
        return sync_slot_none;
    }

    // Global name lookup. Names are unique across collections, so exactly one
    // object matches (or none). O(all objects) - cold path (rekey / rare).
    BaseObject find_by_name(const(char)[] name)
    {
        BaseObject result = null;
        foreach_object((BaseObject obj) nothrow @nogc {
            if (result !is null)
                return;
            if (obj.name[] == name)
                result = obj;
        });
        return result;
    }

    void materialise_component(const(char)[] path, const(char)[] templates, ulong peer_id)
    {
        Address a = Address.parse(path);
        if (!a.valid || a.ns[] != "device")
        {
            log.warning("component add with unsupported path '", path, "'");
            return;
        }
        const(char)[] rest = a.subject;
        const(char)[] dev_id = rest.split!'.';
        Device dev = g_app.devices.find(dev_id, peer_id);
        if (!dev)
            return;     // shape for a device we do not mirror

        DeviceBuilder builder = dev.edit();
        apply_path_templates(builder, rest, templates);
        builder.commit();
    }

    void on_device_lifecycle(Device dev, DeviceLifecycleEvent event)
    {
        if (event != DeviceLifecycleEvent.reclassified || !dev.cid || dev.private_)
            return;
        each_running_peer((SyncPeer p) {
            if (!(p._remote_caps & SyncCaps.templates))
                return;
            foreach (ref r; p._pending_refresh[])
            {
                if (r.device == dev.cid)
                {
                    r.cursor = 0;
                    p.arm_tx();
                    return;
                }
            }
            p._pending_refresh ~= SyncPeer.PendingRefresh(dev.cid);
            p.arm_tx();
        });
    }

    // Include unclassified components so refreshes propagate cleared templates.
    bool pump_refresh(SyncPeer p, SyncEncoder enc, ref SyncPeer.PendingRefresh refresh, uint gen)
    {
        import urt.mem.temp : tconcat;

        Device dev = g_app.devices.container(refresh.device);
        if (!dev)
            return true;

        uint index;
        bool walk(Component c)
        {
            if (index++ >= refresh.cursor)
            {
                if (knows_subtree(p, c))
                {
                    if (p.tx_blocked())
                        return false;
                    char[256] path = void;
                    char[max_template_chain] templates = void;
                    ptrdiff_t len = c.full_path(path);
                    const(char)[] chain = path_templates(c, templates[]);
                    if (len > 0 && len <= path.length && chain)
                        enc.encode_add(p, 0, tconcat("device:", path[0 .. len]), "component", chain, 0, null, dev.peer_id);
                }
                refresh.cursor = index;
                if (!p.send_ok(gen))
                    return false;
            }
            foreach (child; c.components)
                if (!walk(child))
                    return false;
            return true;
        }
        return walk(dev);
    }

    bool knows_subtree(SyncPeer p, Component c)
    {
        static bool introduced(SyncPeer p, EID node)
        {
            SyncHandle h = p.handle_of(node);
            return h != SyncPeer.invalid_handle && !(h & 1);
        }

        if (c.is_device && introduced(p, EID((cast(Device)cast(void*)c).cid)))
            return true;
        foreach (Element* e; c.elements)
            if (e.eid && introduced(p, e.eid))
                return true;
        foreach (child; c.components)
            if (knows_subtree(p, child))
                return true;
        return false;
    }

    // Model-plane introduction: schema pushed before first cite, node bound to a
    // session handle, current value riding the add frame.

    void introduce_device(SyncPeer to, SyncEncoder enc, Device dev)
    {
        import urt.mem.temp : tconcat;

        EID node = EID(dev.cid);
        if (to.handle_of(node) != SyncPeer.invalid_handle)
            return;
        SyncHandle h = to.introduce(node);
        char[max_template_chain] templates = void;
        const(char)[] chain = omit_unclassified_chain(path_templates(dev, templates[]));
        enc.encode_add(to, h, tconcat("device:", dev.id[]), "device", chain, 0, null, dev.peer_id);
    }

    // False requests a retry; the peer remembers which schema frames were sent.
    bool send_element(SyncPeer to, SyncEncoder enc, Element* e, const(char)[] path, uint gen)
    {
        import urt.mem.temp : tconcat;
        import manager.sample : enum_info_name;

        if (!e.format.valid)
            return true;
        const(DataFormat)* fmt = e.data_format;
        if (!wire_serialisable(*fmt))
        {
            log.debug_("skipping unserialisable element ", path);
            return true;
        }
        EID node = e.ensure_eid();
        if (!node)
            return true;
        Device device = g_app.devices.container(node.container);
        if (!device)
            return true;
        if (to.tx_blocked())
            return false;
        SyncHandle h = to.handle_of(node);
        if (h != SyncPeer.invalid_handle)
            return true;
        if (fmt.desc == DataFormat.Desc.enum_)
        {
            const(char)[] ename = enum_info_name(fmt.enum_info);
            if (!ename)
            {
                log.warning("element ", path, " cites an unregistered enum - skipped");
                return true;
            }
            if (!to.enum_seen(fmt.enum_info))
            {
                enc.encode_type_enum(to, ename, fmt.enum_info);
                if (!to.send_ok(gen))
                    return true;
                if (to.tx_blocked())
                    return false;
            }
        }
        bool first;
        uint ft = to.ft_of(e.format, first);
        if (first)
        {
            enc.encode_type_format(to, ft, *fmt);
            if (!to.send_ok(gen))
                return true;
            if (to.tx_blocked())
                return false;
        }
        h = to.introduce(node);
        char[max_template_chain] templates = void;
        const(char)[] chain = omit_unclassified_chain(path_templates(e.parent, templates[]));
        enc.encode_add(to, h, tconcat("device:", path), "element", chain, ft, e, device.peer_id);
        return true;
    }

    bool introduce_element(SyncPeer p, SyncEncoder enc, Element* e, const(char)[] path, uint gen)
    {
        if (!send_element(p, enc, e, path, gen))
            return false;
        if (p.send_ok(gen))
            mark_pending_val(p, e.ensure_eid());
        return true;
    }

    // a one-shot sub's reply for e: its add, then its records over the range, or without one its latest
    bool send_range(SyncPeer p, SyncEncoder enc, Element* e, const(char)[] path, uint gen, ref SyncPeer.PendingSub sub)
    {
        import urt.time : from_unix_time_ns;

        if (sub.range_cursor == ulong.max)
        {
            if (!send_element(p, enc, e, path, gen))
                return false;
            sub.range_cursor = sub.points || !e.has_history ? 0 : read_start(e, sub.from_ms);
        }
        SyncHandle h = p.handle_of(e.ensure_eid());
        if (h == SyncPeer.invalid_handle || !p.send_ok(gen))
        {
            sub.range_cursor = ulong.max;
            return true;
        }
        SysTime to = sub.to_ms ? from_unix_time_ns(sub.to_ms * 1_000_000) : SysTime(ulong.max);
        bool done;
        if (!e.has_history)
            done = e.data_format.kind == SeriesKind.point || e.last_update == SysTime() || e.last_update > to || enc.encode_val(p, h, e, sub.seq);
        else if (sub.points)
            done = send_points(p, enc, e, h, sub, gen);
        else
        {
            bool told_gap;
            done = send_records(p, enc, e, h, sub.range_cursor, told_gap, to, sub.seq, gen);
        }
        if (done)
            sub.range_cursor = ulong.max;
        return done;
    }

    static void mark_pending_val(SyncPeer p, EID node)
    {
        SyncPeer.LiveNode* live = node.raw in p._live_nodes;
        if (!live || live.pending)
            return;
        live.pending = true;
        p._pending_vals ~= node;
    }

    void queue_live_intro(SyncPeer p, EID node)
    {
        if (p._pending_live.length >= SyncPeer.max_pending_live)
        {
            p._live_rescan = true;
            p._rescan_cursor = 0;
        }
        else
        {
            foreach (n; p._pending_live[])
                if (n == node)
                    return;
            p._pending_live ~= node;
        }
        p.arm_tx();
    }

    void pump_live_rescan(SyncPeer p)
    {
        if (!p._live_rescan || !p._pending_live.empty)
            return;
        while (p._rescan_cursor < p._model_subs.length)
        {
            if (p._pending_subs.length >= SyncPeer.max_pending_subs)
                return;
            Address a = Address.parse(p._model_subs[p._rescan_cursor][]);
            ++p._rescan_cursor;
            if (!a.valid || !wildcard_match(a.ns, "device"))
                continue;
            bool queued = false;
            foreach (ref req; p._pending_subs[])
            {
                if (req.pattern[] == a.subject)
                {
                    queued = true;
                    break;
                }
            }
            if (queued)
                continue;
            SyncPeer.PendingSub req;
            req.pattern = a.subject.make_string();
            req.arm = true;
            p._pending_subs ~= req.move;
        }
        p._rescan_cursor = 0;
        p._live_rescan = false;
    }

    bool authored_by(SyncPeer peer, Element* element)
    {
        EID eid = element.ensure_eid();
        Device device = g_app.devices.container(eid.container);
        if (!device)
            return false;
        foreach (entry; element.binding_entries)
        {
            if (entry == Element.binding_end)
                break;
            if (entry < Element.binding_destroyed)
            {
                ubyte index = Element.binding_index(entry);
                assert(index < device.bindings.length);
                if (device.binding_is_peer(index) && device.bindings[index] is peer)
                    return true;
            }
        }
        return false;
    }

    // several patterns may match one node, within one sub or across successive ones; an armed node keeps its position
    void track_live(SyncPeer to, Element* e, ulong from_ms = 0)
    {
        import urt.time : from_unix_time_ns;

        EID node = e.ensure_eid();
        if (!node)
            return;
        to.arm(e, node, from_ms && e.has_history ? e.index_for_time(from_unix_time_ns(from_ms * 1_000_000)) : live_start(e));
        update_pin(e, node);
    }

    // Recomputes the armed set from the surviving patterns, so a node stays armed while any
    // pattern still matches it and no arm count has to be maintained. Survivors keep their
    // cursor: re-seeding record_count would skip everything recorded but not yet sent.
    void rebuild_live_nodes(SyncPeer from)
    {
        Map!(ulong, bool) matched;
        foreach (ref pat; from._model_subs[])
        {
            Address a = Address.parse(pat[]);
            if (!a.valid || !wildcard_match(a.ns, "device"))
                continue;
            foreach (dev; g_app.devices.values)
            {
                if (!dev.cid || dev.private_)
                    continue;
                walk_elements(dev, a.subject, (Element* e, const(char)[] path) {
                    if (authored_by(from, e))
                        return;
                    EID node = e.ensure_eid();
                    if (!node)
                        return;
                    matched.insert(node.raw, true);
                    from.arm(e, node, live_start(e));
                });
            }
        }

        Array!ulong doomed;
        foreach (k; from._live_nodes.keys)
        {
            if (!matched.exists(k))
                doomed ~= k;
        }
        foreach (k; doomed[])
        {
            EID node;
            node.raw = k;
            Element* e = resolve_element(node);
            from.disarm(e, node);
            if (e)
                update_pin(e, node);
        }
    }

    // Creation notification: a node appearing later that matches an armed pattern
    // receives its add when it appears - no dedicated verb.
    void on_element_lifecycle(Element* e, ElementLifecycleEvent event)
    {
        if (event != ElementLifecycleEvent.created)
            return;

        Component c = e.parent;
        while (c && !c.is_device)
            c = c.parent;
        if (!c)
            return;
        Device dev = cast(Device)cast(void*)c;    // extern(C++) has no dynamic cast; is_device checked above
        if (!dev.cid || dev.private_)
            return;

        char[256] buf = void;
        ptrdiff_t len = e.full_path(buf);
        if (len <= 0 || len > buf.length)
            return;
        const(char)[] path = buf[0 .. len];

        each_running_peer((SyncPeer p) {
            if (authored_by(p, e))
                return;
            foreach (ref pat; p._model_subs[])
            {
                Address a = Address.parse(pat[]);
                if (!a.valid || !wildcard_match(a.ns, "device") || !match_path(a.subject, path))
                    continue;
                track_live(p, e);
                if (EID node = e.ensure_eid())
                    queue_live_intro(p, node);
                break;
            }
        });
    }

    SyncPeer remote_writer(Element* e, SyncPeer exclude, out bool local_writer)
    {
        EID eid = e.ensure_eid();
        Device device = g_app.devices.container(eid.container);
        if (!device)
            return null;
        SyncPeer writer;
        foreach (entry; e.binding_entries)
        {
            if (entry == Element.binding_end)
                break;
            if (entry < Element.binding_destroyed)
            {
                ubyte index = Element.binding_index(entry);
                assert(index < device.bindings.length);
                if (!device.binding_is_peer(index))
                {
                    if (Element.binding_access(entry) & Access.write)
                        local_writer = true;
                    continue;
                }
                SyncPeer peer = cast(SyncPeer)cast(void*)device.bindings[index];
                if (peer is exclude || !peer.running || !(Element.binding_access(entry) & Access.write))
                    continue;
                if (peer.handle_of(eid) == SyncPeer.invalid_handle)
                    continue;
                if (!writer || peer._remote_node_id > writer._remote_node_id)
                    writer = peer;
            }
        }
        return writer;
    }

    // Judged against last_update, the clock a sender stamps with, so an invalidated mirror keeps its place in time.
    // `who` is the forwarding subscriber, so the authority's own data never echoes back.
    static void merge_remote_value(Element* e, ref Variant value, ulong t_ms, Subscriber who)
    {
        import urt.time : from_unix_time_ns;

        // a null with no time is no value to report; with one, the value stopped being known then
        if (t_ms > max_model_time_ms || (value.isNull && !t_ms))
            return;
        SysTime timestamp = t_ms ? from_unix_time_ns(t_ms * 1_000_000) : getSysTime();
        if (!model_value_is_newer(e.last_update, t_ms, timestamp))
            return;
        if (value.isNull)
            e.invalidate(timestamp, who);
        else
            e.value(value, timestamp, who);
    }

    // TODO: a mirrored element must not store a local write; it offers the write to the authority and adopts only
    // what the authority applies. This function is the interim: the value is already in the local series when it
    // runs (Element has no gate ahead of the store), so a refusal cannot be reverted and the mirror can show a
    // setpoint nobody honours. Every case below must be handled before this is finished:
    //
    //  1. Local write, authority reachable: a write gate ahead of the store (try_write consults the element's
    //     writable binding; a remote binding forwards and returns without storing). Nothing lands locally.
    //  2. Authority applies: its val feed and its res both carry the applied value; adopt through merge_remote_value
    //     with the authority's timestamp, never the mirror clock (a local stamp can reject the confirmation on skew).
    //     Adopting from the res needs the element resolvable from PendingForward (an EID, not a pointer).
    //  3. Authority refuses (err): nothing to revert once 1 is in; surface the refusal (log now, element status
    //     later) so the writer learns the value was not taken.
    //  4. Samples during the round trip: already safe, the res is ordered after every val the authority emitted
    //     before applying and before every val after, on the same session. No back-door needed.
    //  5. Authority unreachable: retain the write as tentative per element (value + local change time), outside
    //     the series; flush when the authority's peer attaches. model_set must carry the write's timestamp so the
    //     flush is judged newer-wins against samples the authority took meanwhile; a rejected flush is answered by
    //     the authority's own value through the feed. A peer detaching with a forward in flight (the sweep in
    //     detach_peer) re-enters this state instead of dropping the write.
    //  6. Several writes while unreachable: keep the latest per element. A node producing a sample series into
    //     an element is its authority, not a mirror; that is an ownership arrangement, not retention.
    void on_mirror_write(ref const SampleUpdate update)
    {
        if (!update.value_ready)
            return;
        Element* e = cast(Element*)update.element;
        bool local_writer;
        SyncPeer writer = remote_writer(e, null, local_writer);
        if (local_writer)
            return;
        if (!writer)
        {
            log.warning("write to '", e.id[], "' dropped: authority unreachable");
            return;
        }
        SyncHandle h = writer.handle_of(e.ensure_eid());
        if (h == SyncPeer.invalid_handle)
            return;
        uint seq = alloc_seq();
        pending_forwards[seq] = PendingForward(null, 0, PendingKind.local_set, writer);
        encoder_for(writer._encoder).encode_model_set(writer, seq, h, update.value);
    }

    Device find_or_create_device(const(char)[] id, ulong peer_id)
    {
        if (Device device = g_app.devices.find(id, peer_id))
            return device;
        DeviceBuilder builder = g_app.devices.create(id, peer_id);
        return builder.device;
    }

    bool has_open_console(SyncPeer peer)
    {
        foreach (pending; pending_sync_consoles.values)
            if (pending.peer is peer)
                return true;
        return false;
    }

    uint open_console(SyncPeer peer, ushort width, ushort height, ClientFeatures features, const(char)[] terminal_type, SyncConsoleHandler handler)
    {
        if (!peer || !peer.running || handler is null || has_open_console(peer))
            return 0;
        uint seq = alloc_seq();
        pending_sync_consoles[seq] = PendingSyncConsole(peer, handler);
        encoder_for(peer._encoder).encode_console(peer, seq, SyncConsoleEvent.open, null, SyncConsoleTerminal(width, height, features, terminal_type));
        return (seq in pending_sync_consoles) !is null ? seq : 0;
    }

    void send_console_input(SyncPeer peer, uint seq, const(char)[] data)
    {
        PendingSyncConsole* pending = seq in pending_sync_consoles;
        if (pending && pending.peer is peer && data.length)
            encoder_for(peer._encoder).encode_console(peer, seq, SyncConsoleEvent.input, data);
    }

    void update_console_terminal(SyncPeer peer, uint seq, ushort width, ushort height, ClientFeatures features, const(char)[] terminal_type)
    {
        PendingSyncConsole* pending = seq in pending_sync_consoles;
        if (pending && pending.peer is peer)
            encoder_for(peer._encoder).encode_console(peer, seq, SyncConsoleEvent.terminal, null, SyncConsoleTerminal(width, height, features, terminal_type));
    }

    void close_console(SyncPeer peer, uint seq)
    {
        PendingSyncConsole* pending = seq in pending_sync_consoles;
        if (!pending || pending.peer !is peer)
            return;
        pending_sync_consoles.remove(seq);
        if (peer.running)
            encoder_for(peer._encoder).encode_console(peer, seq, SyncConsoleEvent.close);
    }

    void console_stream_closed(SyncPeer peer, uint seq, bool notify)
    {
        if (!peer || peer._console_seq != seq)
            return;
        peer._console_session = null;
        peer._console_seq = 0;
        if (notify && peer.running)
            encoder_for(peer._encoder).encode_console(peer, seq, SyncConsoleEvent.closed);
    }

    uint alloc_seq()
    {
        for (;;)
        {
            uint s = ++next_seq;
            if (s == 0)
                continue;
            if ((s in pending_forwards) is null && (s in pending_sync_consoles) is null && (s in pending_captures) is null)
                return s;
        }
    }
}


package void collect_superseded(SyncPeer[] peers, SyncPeer from, ulong node_id, ref Array!SyncPeer superseded)
{
    foreach (p; peers)
        if (p !is from && p._remote_node_id == node_id && !p.disabled)
            superseded ~= p;
}


private:

void warn_unknown_cid(SyncPeer peer, const(char)[] prefix, CID target)
{
    SyncModule.log.warning(prefix, peer.name[], "' for unknown CID ", target.raw);
}

void warn_abstract_type(SyncPeer peer, const(char)[] prefix, const(char)[] type)
{
    SyncModule.log.warning(prefix, peer.name[], "' for abstract type '", type, "'");
}

void warn_unusable_handle(SyncPeer peer, const(char)[] prefix, SyncHandle handle)
{
    SyncModule.log.warning(prefix, peer.name[], "' with unusable handle ", handle);
}

enum max_model_time_ms = ulong.max / 1_000_000;

enum max_template_chain = 256;

// Root-first templates terminated by '/'; null on overflow, never a partial chain.
const(char)[] path_templates(Component leaf, char[] buffer)
{
    static bool put(Component c, char[] buffer, ref size_t len)
    {
        if (c.parent && !put(c.parent, buffer, len))
            return false;
        const(char)[] t = c.template_[];
        if (len + t.length + 1 > buffer.length)
            return false;
        buffer[len .. len + t.length] = t;
        len += t.length;
        buffer[len++] = '/';
        return true;
    }
    size_t len;
    return put(leaf, buffer, len) ? buffer[0 .. len] : null;
}

const(char)[] omit_unclassified_chain(const(char)[] chain) pure
{
    foreach (c; chain)
        if (c != '/')
            return chain;
    return null;
}

const(char)[] component_path(const(char)[] element_path) pure
{
    size_t dot = element_path.findLast('.');
    return dot < element_path.length ? element_path[0 .. dot] : null;
}

// Empty segments clear templates; an absent chain leaves them unchanged.
void apply_path_templates(ref DeviceBuilder b, const(char)[] path, const(char)[] templates)
{
    if (templates.empty)
        return;

    Component c = b.device;
    c.template_ = templates.split!('/', false, false).make_string();
    while (!path.empty && !templates.empty)
    {
        c = b.component(c, path.split!'.');
        c.template_ = templates.split!('/', false, false).make_string();
    }
}

bool model_value_is_newer(SysTime current, ulong t_ms, SysTime timestamp) pure
{
    import urt.time : unix_time_ns;

    return current == SysTime() || (t_ms ? t_ms > unix_time_ns(current) / 1_000_000 : timestamp > current);
}

void sync_model_sub(Session session, SyncPeer peer, const(char)[] pattern, Nullable!bool once)
{
    SyncModule* mod = get_module!SyncModule;
    const(char)[][1] patterns = [pattern];
    encoder_for(peer._encoder).encode_model_sub(peer, mod.alloc_seq(), patterns[], !once || once.value);
}

CommandState sync_log_sub(Session session, const(char)[] peer, Nullable!Severity severity, Nullable!(const(char)[]) tag)
{
    SyncModule* mod = get_module!SyncModule;
    SyncPeer target;
    foreach (p; mod.peers[])
    {
        if (p.name[] == peer)
        {
            target = p;
            break;
        }
    }
    if (!target)
    {
        session.write_line("no such sync peer: ", peer);
        return null;
    }

    bool off = !severity;
    target.request_logs(off ? Severity.info : severity.value, off, tag ? tag.value : null);
    return null;
}

CommandState sync_capture(Session session, SyncPeer peer, const(char)[] iface, Nullable!PacketType type, Nullable!PacketDirection direction, Nullable!uint count, Nullable!Duration duration, Nullable!uint bytes)
{
    if (!peer || !peer.running)
    {
        session.write_line("sync peer is not active");
        return null;
    }
    if (!peer.capture_supported || !(peer._remote_caps & SyncCaps.capture))
    {
        session.write_line("sync peer '", peer.name[], "' has no capture capability");
        return null;
    }
    if (iface.length == 0)
    {
        session.write_line("capture requires a remote interface name");
        return null;
    }

    PacketDirection dir = direction ? direction.value : PacketDirection.both;
    if (dir != PacketDirection.incoming && dir != PacketDirection.outgoing && dir != PacketDirection.both)
    {
        session.write_line("capture direction must be incoming, outgoing, or both");
        return null;
    }
    uint payload_bytes = bytes ? bytes.value : 64;
    if (payload_bytes > capture_max_payload_bytes)
        payload_bytes = capture_max_payload_bytes;

    RemoteCaptureState state = alloc!RemoteCaptureState(session, peer, iface, type ? type.value : PacketType.unknown, dir, count ? count.value : 0, duration ? duration.value : Duration.zero, payload_bytes);
    if (!state.armed)
    {
        free(state);
        session.write_line("could not request capture from '", peer.name[], "'");
        return null;
    }
    session.write_line("Requesting capture of '", iface, "' from '", peer.name[], "' (Ctrl+C to stop)");
    return state;
}

final class RemoteCaptureState : CommandState
{
nothrow @nogc:

    this(Session session, SyncPeer peer, const(char)[] iface, PacketType type, PacketDirection direction, uint limit, Duration duration, uint payload_bytes)
    {
        super(session, null);
        _module = get_module!SyncModule;
        _peer = peer;
        _begun = getTime();
        _limit = limit;
        _duration = duration;
        _payload_bytes = payload_bytes;
        peer.subscribe(&peer_state_change);
        _peer_subscribed = true;
        _id = _module.request_capture(peer, iface, type, direction, &capture_frame, &capture_status);
    }

    ~this()
    {
        close();
    }

    bool armed() const pure
        => _id != 0;

    override CommandCompletionState update()
    {
        if (_cancelled || _failed || !_peer || !_peer.running || (_limit && _captured >= _limit) || (_duration > Duration.zero && getTime() - _begun >= _duration))
        {
            bool cancelled = _cancelled;
            close();
            if (!cancelled)
                session.write_line(_captured, " packets captured");
            return cancelled ? CommandCompletionState.cancelled : CommandCompletionState.finished;
        }
        return CommandCompletionState.in_progress;
    }

    override void request_cancel()
    {
        _cancelled = true;
        close_capture();
    }

private:
    SyncModule* _module;
    ObjectRef!SyncPeer _peer;
    MonoTime _begun;
    Duration _duration;
    uint _id;
    uint _limit;
    uint _payload_bytes;
    uint _captured;
    bool _peer_subscribed;
    bool _cancelled;
    bool _failed;

    void capture_frame(uint id, SyncPeer, const(char)[] iface, PacketDirection direction, ulong elapsed_us, PacketType, const(char)[] header, const(ubyte)[] payload)
    {
        if (id != _id || (_limit && _captured >= _limit))
            return;
        ++_captured;
        write_capture_line(session, _begun, _begun + usecs(elapsed_us), iface, direction, header, payload, _payload_bytes);
    }

    void capture_status(uint id, SyncPeer, const(char)[] error)
    {
        if (id != _id)
            return;
        if (error.length)
        {
            session.write_line("Capture failed: ", error);
            _id = 0;
            _failed = true;
        }
    }

    void peer_state_change(ActiveObject, StateSignal signal)
    {
        if (signal != StateSignal.online)
            _failed = true;
    }

    void close_capture()
    {
        if (!_id)
            return;
        _module.cancel_capture(_id);
        _id = 0;
    }

    void close()
    {
        close_capture();
        if (_peer_subscribed)
        {
            if (SyncPeer peer = _peer)
                peer.unsubscribe(&peer_state_change);
            _peer_subscribed = false;
        }
    }
}


unittest
{
    import urt.mem;

    SyncPeer a = alloc!SyncPeer(CID(1));
    scope(exit) free(a);
    SyncPeer b = alloc!SyncPeer(CID(2));
    scope(exit) free(b);
    SyncPeer c = alloc!SyncPeer(CID(3));
    scope(exit) free(c);

    a._remote_node_id = 0xF993;
    b._remote_node_id = 0xF993;
    c._remote_node_id = 0;          // no hello identity (a browser): never reconciled

    SyncPeer[3] peers = [a, b, c];
    Array!SyncPeer superseded;

    // the announcing session is kept; its namesake goes
    collect_superseded(peers[], b, 0xF993, superseded);
    assert(superseded.length == 1 && superseded[0] is a);

    // a session already going down is not superseded again
    a.disabled(true);
    superseded.clear();
    collect_superseded(peers[], b, 0xF993, superseded);
    assert(superseded.length == 0);

    // an identity-less peer matches nothing, and node 0 supersedes nothing
    superseded.clear();
    collect_superseded(peers[], c, c._remote_node_id, superseded);
    assert(superseded.length == 0);

    SysTime current = from_unix_time_ns(1_999_999);
    assert(!model_value_is_newer(current, 1, from_unix_time_ns(1_000_000)));
    assert(model_value_is_newer(current, 2, from_unix_time_ns(2_000_000)));
    assert(!model_value_is_newer(current, 0, current));
    assert(model_value_is_newer(current, 0, current + nsecs(1_000)));

    import manager.component : ComponentEvent;
    import manager.device : DeviceTable;
    import manager.series : register_value_format;

    DeviceTable devices;
    char[max_template_chain] buffer = void;

    Device authority;
    Component meter;
    {
        DeviceBuilder builder = devices.create("authority");
        authority = builder.device;
        authority.template_ = StringLit!"Vehicle";
        Component port = builder.component("connection", "Port");
        meter = builder.component(port, "meter", "EnergyMeter");
        builder.element(meter, "power", register_value_format!float());
        builder.commit();
    }
    assert(path_templates(authority, buffer[]) == "Vehicle/");
    assert(path_templates(meter, buffer[]) == "Vehicle/Port/EnergyMeter/");

    // Refreshes state empty templates; introductions omit wholly unclassified chains.
    Device plain;
    Component bare;
    {
        DeviceBuilder builder = devices.create("plain");
        plain = builder.device;
        bare = builder.component("status");
        builder.commit();
    }
    assert(path_templates(plain, buffer[]) == "/");
    assert(path_templates(bare, buffer[]) == "//");
    assert(omit_unclassified_chain("//") is null && omit_unclassified_chain("/") is null && omit_unclassified_chain(null) is null);
    assert(omit_unclassified_chain("/Port/") == "/Port/");

    // Overflow must not produce a partial chain.
    char[8] cramped = void;
    assert(path_templates(meter, cramped[]) is null);
    assert(path_templates(authority, cramped[]) == "Vehicle/");

    assert(component_path("connection.meter.power") == "connection.meter");
    assert(component_path("power") is null);

    static struct Watch
    {
    nothrow @nogc:
        uint tree_changes;
        uint reclassified;
        Device last;
        void on_tree(Component, ComponentEvent event)
        {
            if (event == ComponentEvent.tree_changed)
                ++tree_changes;
        }
        void on_device(Device d, DeviceLifecycleEvent event)
        {
            if (event == DeviceLifecycleEvent.reclassified)
            {
                ++reclassified;
                last = d;
            }
        }
    }
    // the lifecycle registry has no removal, so the watcher outlives this block
    static Watch watch;
    register_device_lifecycle_handler(&watch.on_device);

    Device mirror;
    {
        DeviceBuilder builder = devices.create("mirror");
        mirror = builder.device;
        builder.commit();
    }
    mirror.subscribe(&watch.on_tree);

    void apply(const(char)[] path, const(char)[] templates)
    {
        watch.tree_changes = 0;
        watch.reclassified = 0;
        DeviceBuilder builder = mirror.edit();
        apply_path_templates(builder, path, templates);
        builder.commit();
    }

    apply("connection.meter", "Vehicle/Port/EnergyMeter/");
    assert(watch.tree_changes == 1 && watch.reclassified == 1 && watch.last is mirror);
    assert(mirror.template_[] == "Vehicle");
    Component mirrored_port = mirror.find_component("connection");
    assert(mirrored_port && mirrored_port.template_[] == "Port");
    Component mirrored_meter = mirrored_port.find_component("meter");
    assert(mirrored_meter && mirrored_meter.template_[] == "EnergyMeter");
    assert(path_templates(mirrored_meter, buffer[]) == "Vehicle/Port/EnergyMeter/");

    // A root-only change still notifies consumers.
    apply(null, "Charger/");
    assert(mirror.template_[] == "Charger" && watch.tree_changes == 1 && watch.reclassified == 1);

    // Repeated templates do not notify consumers.
    apply("connection.meter", "Charger/Port/EnergyMeter/");
    assert(watch.tree_changes == 0 && watch.reclassified == 0);

    // An absent chain preserves existing templates.
    apply("connection.meter", null);
    assert(watch.reclassified == 0 && mirrored_port.template_[] == "Port");

    // An empty segment clears only that component.
    apply("connection.meter", "Charger//EnergyMeter/");
    assert(watch.reclassified == 1);
    assert(mirrored_port.template_.length == 0 && mirrored_meter.template_[] == "EnergyMeter");
    assert(mirror.template_[] == "Charger");

    // The root can be cleared independently.
    apply(null, "/");
    assert(watch.reclassified == 1 && mirror.template_.length == 0);

    // a chain shorter than the path speaks only for the nodes it names
    apply("connection.meter", "Charger/");
    assert(mirror.template_[] == "Charger" && mirrored_meter.template_[] == "EnergyMeter");

    // Initial classification does not emit a reclassification event.
    watch.reclassified = 0;
    {
        DeviceBuilder builder = devices.create("fresh");
        builder.device.template_ = StringLit!"Vehicle";
        builder.component("connection", "Port");
        builder.commit();
    }
    assert(watch.reclassified == 0);
}

unittest
{
    import urt.si.quantity : Quantity;
    import urt.si.unit : ScaledUnit, Volt;
    import urt.time : from_unix_time_ns, unix_time_ns;
    import manager.series : SeriesKind, ValueType;

    // A source's invalidation reaches its mirror as it would on the wire: null, stamped with the source's last_update.
    static immutable DataFormat volts = DataFormat(ValueType.f64, SeriesKind.held, ScaledUnit(Volt));
    Element source, mirror;
    source.format = register_format(volts);
    mirror.format = register_format(volts);
    ulong stamp(ref Element e) => unix_time_ns(e.last_update) / 1_000_000;

    source.value(Quantity!double(3.3, ScaledUnit(Volt)), from_unix_time_ns(1_000_000_000));
    Variant sent = source.value;
    SyncModule.merge_remote_value(&mirror, sent, stamp(source), null);
    assert(mirror.value.isQuantity);

    source.invalidate(from_unix_time_ns(2_000_000_000));
    Variant gone = source.value;
    assert(gone.isNull);
    SyncModule.merge_remote_value(&mirror, gone, stamp(source), null);
    assert(mirror.value.isNull);

    // an older sample replayed after the invalidation does not revive the reading; a newer one does
    Variant replay = Variant(Quantity!double(3.3, ScaledUnit(Volt)));
    SyncModule.merge_remote_value(&mirror, replay, 1000, null);
    assert(mirror.value.isNull);
    Variant fresh = Variant(Quantity!double(3.1, ScaledUnit(Volt)));
    SyncModule.merge_remote_value(&mirror, fresh, 3000, null);
    assert(mirror.value.isQuantity);

    source.value(Quantity!double(3.2, ScaledUnit(Volt)), from_unix_time_ns(4_000_000_000));
    Variant live = source.value;
    SyncModule.merge_remote_value(&mirror, live, stamp(source), null);
    assert(mirror.value.isQuantity);

    // a mirror with no value keeps an invalidation's time, and an older replay does not land behind it
    Element unset;
    unset.format = register_format(volts);
    Variant none;
    SyncModule.merge_remote_value(&unset, none, 2000, null);
    Variant older = Variant(Quantity!double(3.3, ScaledUnit(Volt)));
    SyncModule.merge_remote_value(&unset, older, 1000, null);
    assert(unset.value.isNull);

    // an untimed null reports nothing
    SyncModule.merge_remote_value(&mirror, live, 6000, null);
    SyncModule.merge_remote_value(&mirror, none, 0, null);
    assert(mirror.value.isQuantity);

    source.teardown();
    mirror.teardown();
    unset.teardown();
}
