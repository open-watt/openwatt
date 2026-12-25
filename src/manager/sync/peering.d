module manager.sync.peering;

import urt.array;
import urt.conv : format_uint;
import urt.inet;
import urt.log;
import urt.map;
import urt.mem;
import urt.mem.temp : tconcat;
import urt.meta.nullable;
import urt.string;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.console;
import manager.features : has;
import manager.plugin;
import manager.sync : SyncModule;
import manager.sync.discovery;
import manager.sync.encoder : encoder_for, SyncEncoderKind;
import manager.sync.peer : SyncPeer;

static if (has!"fs")
{
    import urt.result : InternalResult;

    import manager.fs : FileRequest, FileTransfer, Result, delete_file, load_file, missing, save_file;
}

import router.iface;
import router.iface.ethernet : EthernetStation;

static if (has!"rdp")
    import router.iface.rdp : RDPEndpoint, rdp_open;

nothrow @nogc:


alias log = Log!"peering";

enum fleet_id_file = "conf/fleet.id";

struct SyncPeeringModule
{
    mixin DeclareStaticModule!"sync.peering";
    static __gshared SyncPeeringModule module_state;
nothrow @nogc:

    @disable this(this);

    void pre_init()
    {
        _collect_logs = true;
        _log_severity = Severity.info;
        _priority = 100;
    }

    void init()
    {
        g_app.register_enum!PeerRole();
        g_app.console.register_command!(peering_set, "set")("/sync/peering", &this);
        g_app.console.register_command!(peering_print, "print")("/sync/peering", &this);
        g_app.console.register_command!(peering_reset, "reset")("/sync/peering", &this);
        load_allegiance();
    }

    void update()
    {
        if (!_enabled)
            return;

        MonoTime now = getTime();

        // The leaf dials. A member with no inbound surface - behind a NAT, or simply not
        // listening - still reaches its fleet, and the authority keeps no per-candidate
        // dial state for nodes that may never answer.
        if (_role == PeerRole.member)
        {
            foreach (kvp; _attempts[])
            {
                ref a = kvp.value;
                if (!failed(kvp.key, a, now))
                    continue;
                log.warning("session to authority ", hex_id(kvp.key)[], a.dropped ? " dropped and was not claimed again" : " stalled in setup");
                fail_attempt(kvp.key, a);
            }

            if (now < _next_sweep)
                return;
            _next_sweep = now + sweep_interval;
            static if (has!"rdp")
                sweep_authorities(now);
            return;
        }

        if (_role != PeerRole.authority)
            return;

        // claims ride the sessions members open to us; nothing to dial, nothing to back off
        prune_issued();
        if (now < _next_sweep)
            return;
        _next_sweep = now + sweep_interval;
        claim_inbound(now);
    }

    static if (has!"rdp")
    {
        // Every authority this node can see and is allowed to join. An adopted member talks
        // only to its own fleet; a factory node talks to whoever answers, and the authority
        // decides whether to keep it.
        final void sweep_authorities(MonoTime now)
        {
            foreach (kvp; get_module!SyncDiscoveryModule.neighbors[])
            {
                ref n = kvp.value;
                if (n.role != PeerRole.authority)
                    continue;

                const(char)[] mine = bound_cluster[];
                if (mine.length && n.cluster.length && n.cluster[] != mine)
                    continue;

                if (ClaimAttempt* a = kvp.key in _attempts)
                    if (a.peer)
                        continue;

                NeighborLink* link = n.best_link(now);
                if (!link)
                    continue;
                start_session(kvp.key, n, *link);
            }
        }
    }

    // Claim the members that have opened a session to us and pass the filter. The beacon
    // carries the adoption state that decides key handover, so a node we have not heard
    // from yet waits for a later pass rather than being guessed at.
    void claim_inbound(MonoTime now)
    {
        get_module!SyncModule.each_running_peer((SyncPeer p) { claim_over(p, now); });
    }

    void arm_logs(SyncPeer p)
    {
        if (_collect_logs)
            p.request_logs(_log_severity, false, null);
        else
            p.request_logs(_log_severity, true, null);
    }

    void arm_claimed_logs()
    {
        foreach (kvp; _issued[])
            if (kvp.value.acked && kvp.value.peer)
                arm_logs(kvp.value.peer);
    }

    version (unittest)
        void delegate(SyncPeer) nothrow @nogc test_arm_delegation;

    void arm_delegation(SyncPeer p)
    {
        version (unittest)
        {
            if (test_arm_delegation)
            {
                test_arm_delegation(p);
                return;
            }
        }
        arm_logs(p);
        const(char)[][1] patterns = ["device:**"];
        encoder_for(p._encoder).encode_model_sub(p, get_module!SyncModule.alloc_seq(), patterns[], false);
    }

    void claim_over(SyncPeer p, MonoTime now)
    {
        if (!p.running || p._remote_role != PeerRole.member)
            return;
        ulong node_id = p._remote_node_id;
        if (!node_id)
            return;
        if (node_id in _issued)
            return;

        Neighbor* n = node_id in get_module!SyncDiscoveryModule.neighbors;
        if (!n)
            return;
        if (!wildcard_match(_claim.length ? _claim[] : "*", n.name[]))
            return;
        if (n.cluster.length && _cluster.length && n.cluster[] != _cluster[])
            return;

        bool handover = !n.adopted;
        if (handover && !_secret.length)
        {
            if (_allegiance_unknown)
                return;
            mint_fleet_key();
        }

        if (issue_claim(p, node_id, now, handover ? _secret[] : null))
            log.info("claiming node ", hex_id(node_id)[], " ('", n.name, "') over its session", handover ? " (adoption)" : "");
    }

    // A claim= peer is a fixed pair: no neighbour table, claim filter or key handover.
    void claim_sibling(SyncPeer p, MonoTime now)
    {
        prune_issued();
        ulong node_id = p._remote_node_id;
        if (!p.running || p._remote_role != PeerRole.member || !node_id || node_id in _issued)
            return;
        if (issue_claim(p, node_id, now, null))
            log.info("claiming node ", hex_id(node_id)[], " over '", p.name[], "'");
    }

    // An inbound session is the member's to keep alive; when it goes, so does the claim.
    void prune_issued()
    {
        Array!ulong ended;
        foreach (kvp; _issued[])
            if (!kvp.value.peer || !kvp.value.peer.running)
                ended ~= kvp.key;
        foreach (id; ended[])
        {
            log.info("session from node ", hex_id(id)[], " ended");
            _issued.remove(id);
        }
    }

    void peering_set(Session session, Nullable!bool enabled, Nullable!PeerRole role, Nullable!(const(char)[]) cluster, Nullable!uint priority, Nullable!(const(char)[]) claim, Nullable!(const(char)[]) secret, Nullable!bool collect_logs, Nullable!Severity log_severity)
    {
        bool cluster_conflict = claimed && cluster && cluster.value[] != bound_cluster[];

        if (enabled)
            _enabled = enabled.value;
        if (role)
        {
            _role = role.value;
            if (!enabled)
                _enabled = true;    // setting a role is the opt-in
        }
        if (cluster)
            _cluster = cluster.value.make_string();
        if (priority)
            _priority = priority.value;
        if (claim)
            _claim = claim.value.make_string();
        if (secret)
            _secret = secret.value.make_string();
        if (collect_logs || log_severity)
        {
            if (collect_logs)
                _collect_logs = collect_logs.value;
            if (log_severity)
                _log_severity = log_severity.value;
            arm_claimed_logs();   // apply the change to members already claimed
        }

        // config is intent; live claims that contradict it are released rather than
        // silently retained (which would admit claimants from two clusters at once)
        if (claimed && (cluster_conflict || !_enabled || _role != PeerRole.member))
        {
            session.write_line("note: released ", _claimants.length, " live claim(s)");
            log.warning("reconfigured while claimed; releasing ", _claimants.length, " claimant(s)");
            release_claimants();
            _adopted_cluster = String();
        }

        // config cannot walk a node out of a fleet: allegiance outlives it, so a contradicting
        // cluster= would leave every claim refused as "wrong fleet" with no visible cause
        if (cluster && _allegiance_cluster.length && cluster.value[] != _allegiance_cluster[])
            session.write_line("note: node is adopted into fleet '", _allegiance_cluster[], "'; claims from '", cluster.value, "' stay refused until /sync/peering reset");

        if (_role == PeerRole.member && _claim.length)
            session.write_line("note: claim filter is ignored for role=member");

        apply_peering_state();
    }

    void peering_print(Session session)
    {
        session.write_line("enabled:  ", _enabled ? "yes" : "no");
        session.write_line("role:     ", role_name(_role));
        if (_cluster.length)
            session.write_line("cluster:  ", _cluster[]);
        if (_role == PeerRole.authority)
        {
            session.write_line("priority: ", _priority);
            session.write_line("claim:    ", _claim.length ? _claim[] : "*");
            session.write_line("logs:     ", _collect_logs ? severity_names[_log_severity] : "off");
            foreach (kvp; _attempts[])
            {
                ref const a = kvp.value;
                if (a.peer)
                    session.write_line("claim:    ", hex_id(kvp.key)[], " (", a.peer.name[], ") ", a.claimed ? "claimed" : "pending");
            }
        }
        if (_role == PeerRole.member)
        {
            if (_allegiance_cluster.length)
                session.write_line("fleet:    ", _allegiance_cluster[], " (adopted; /sync/peering reset returns to factory)");
            session.write_line("state:    ", claimed ? "claimed" : "unbound");
            foreach (ref c; _claimants[])
                session.write_line("claimant: ", hex_id(c.node_id)[], " (", c.peer.name[], ") cluster=", bound_cluster[], " priority=", c.priority);
        }

        if (!_enabled)
            return;

        size_t members, unbound, authorities;
        foreach (kvp; get_module!SyncDiscoveryModule.neighbors[])
        {
            ref n = kvp.value;
            if (n.role == PeerRole.authority)
                ++authorities;
            else if (n.role == PeerRole.member)
            {
                ++members;
                if (!n.claimed)
                    ++unbound;
            }
        }
        session.write_line("neighbours: ", members, " members (", unbound, " unbound), ", authorities, " authorities");
    }

    bool claimed() const pure
        => _claimants.length > 0;

    // The cluster this node is bound to: config wins, then persisted fleet allegiance,
    // then a cluster adopted for this session by the first claimant.
    final const(char)[] bound_cluster() const pure
        => _cluster.length ? _cluster[] : _allegiance_cluster.length ? _allegiance_cluster[] : _adopted_cluster[];

    // A claim arrived on the sync channel; accept binds this member to the
    // claimant's cluster. Multiple claimants from one cluster are the
    // dual-authority shape; a second cluster is refused.
    void handle_claim(SyncPeer from, uint seq, const(char)[] cluster, uint priority, const(char)[] auth, const(char)[] key)
    {
        auto enc = encoder_for(from._encoder);

        if (!_enabled || _role != PeerRole.member)
        {
            enc.encode_err(from, seq, "access_denied", "not a claimable member");
            return;
        }
        if (!from._remote_node_id)
        {
            log.warning("claim from '", from.name[], "' without hello identity; refused");
            enc.encode_err(from, seq, "access_denied", "no identity");
            return;
        }
        if (_allegiance_unknown)
        {
            enc.encode_err(from, seq, "busy", "fleet allegiance not yet read");
            return;
        }
        if (from._remote_role != PeerRole.authority)
        {
            log.warning("claim from '", from.name[], "' which did not announce as an authority; refused");
            enc.encode_err(from, seq, "access_denied", "not an authority");
            return;
        }
        if (_secret.length)
        {
            char[64] expected = void;
            if (!claim_auth(from.local_nonce(), cluster, expected) || !hmac_equal(auth, expected))
            {
                log.warning("claim from '", from.name[], "' refused: bad auth");
                enc.encode_err(from, seq, "access_denied", "bad auth");
                return;
            }
        }
        if (_cluster.length && cluster[] != _cluster[])
        {
            enc.encode_err(from, seq, "access_denied", "wrong cluster");
            return;
        }
        if (_allegiance_cluster.length && cluster[] != _allegiance_cluster[])
        {
            enc.encode_err(from, seq, "access_denied", "wrong fleet");
            return;
        }
        if (claimed && cluster[] != bound_cluster[])
        {
            enc.encode_err(from, seq, "claimed", "bound to another cluster");
            return;
        }

        ulong dialled;
        ClaimAttempt* attempt = find_attempt(from, &dialled);
        if (attempt && failed(dialled, *attempt, getTime()))
        {
            enc.encode_err(from, seq, "busy", "session is being torn down");
            return;
        }

        foreach (ref c; _claimants[])
        {
            if (c.peer is from)
            {
                c.priority = priority;  // re-claim on a live session refreshes the terms
                enc.encode_res(from, seq);
                return;
            }
        }

        if (!_secret.length && key.length)
        {
            // the TOFU handover: a factory node adopts the fleet that claims it, key and
            // all, and holds that allegiance across reboots until factory reset
            _secret = key.make_string();
            _allegiance_cluster = cluster.make_string();
            persist_allegiance();
            log.notice("adopted into fleet '", cluster, "' by node ", hex_id(from._remote_node_id)[], "; allegiance persisted (/sync/peering reset returns to factory)");
        }
        else if (!bound_cluster.length && !claimed)
        {
            _adopted_cluster = cluster.make_string();
            log.warning("claimed into cluster '", cluster, "' by '", from.name[], "' with no local cluster configured; set cluster= to pin this node");
        }

        _claimants ~= Claimant(from._remote_node_id, from, priority);
        if (attempt)
        {
            attempt.claimed = true;
            attempt.dropped = false;
        }

        // subordination includes clock discipline: the first claimant becomes this node's
        // time authority. TODO: follow the elected-active authority once the election lands.
        if (_claimants.length == 1)
            from.grant_claim_time_authority();

        log.info("claimed by node ", hex_id(from._remote_node_id)[], " ('", from.name[], "') cluster='", bound_cluster, "'");

        apply_announce_state();
        enc.encode_res(from, seq);
    }

    // Factory reset of fleet state: allegiance, key, session claims. The node beacons
    // unbound-and-unadopted again, so a sweeping authority may immediately re-adopt it;
    // reset before moving the hardware, or disable its old authority's claim filter.
    void peering_reset(Session session)
    {
        _allegiance_unknown = false;
        _secret = String();
        _allegiance_cluster = String();
        _adopted_cluster = String();
        release_claimants();
        persist_allegiance();
        apply_announce_state();
        log.notice("fleet allegiance cleared; node is back to factory");
        session.write_line("fleet allegiance cleared; node is back to factory (unbound)");
    }

    // Sync module calls this as a peer detaches; the claim dies with the session.
    void peer_detached(SyncPeer p)
    {
        foreach (kvp; _issued[])
        {
            if (kvp.value.peer is p)
            {
                log.info("session from node ", hex_id(kvp.key)[], " ended");
                _issued.remove(kvp.key);
                break;
            }
        }
        ClaimAttempt* attempt = find_attempt(p);
        if (attempt && attempt.claimed)
        {
            attempt.claimed = false;
            attempt.dropped = true;
        }
        foreach (i, ref c; _claimants[])
        {
            if (c.peer is p)
            {
                if (attempt)
                {
                    MonoTime now = getTime();
                    if (now >= attempt.next_window)
                    {
                        attempt.deadline = now + claim_timeout;
                        attempt.next_window = now + window_spacing;
                    }
                }
                p.revoke_claim_time_authority();
                _claimants.remove(i);
                if (!claimed)
                {
                    _adopted_cluster = String();
                    log.info("last claimant detached; reverting to unbound");
                    apply_announce_state();
                }
                else
                    _claimants[0].peer.grant_claim_time_authority();
                return;
            }
        }
    }

    // res/err routing from the sync module: true when the seq belonged to a claim we sent.
    bool claim_response(SyncPeer from, uint seq, bool ok, const(char)[] code, const(char)[] text)
    {
        foreach (kvp; _issued[])
        {
            ref c = kvp.value;
            if (c.peer !is from || c.seq != seq || c.acked)
                continue;
            if (ok)
            {
                c.acked = true;
                log.info("claimed node ", hex_id(kvp.key)[], " ('", from.name[], "')");
                arm_delegation(from);
            }
            else
            {
                log.warning("claim of node ", hex_id(kvp.key)[], " refused: ", code, " (", text, ")");
                _issued.remove(kvp.key);
            }
            return true;
        }
        return false;
    }

package:
    bool     _enabled;
    PeerRole _role;
    bool     _collect_logs;      // an authority taps its claimed members' logs by default
    bool     _allegiance_unknown;
    Severity _log_severity;
    String   _cluster;
    uint     _priority;
    String   _claim;
    String   _secret;

    struct Claimant
    {
        ulong node_id;
        SyncPeer peer;
        uint priority;
    }
    Array!Claimant _claimants;
    String _adopted_cluster;      // session-adopted (bench, keyless); dies with the last claimant
    String _allegiance_cluster;   // persisted fleet allegiance; dies at factory reset

    static if (has!"fs")
    {
        FileTransfer _allegiance_io;
        FileRequest _allegiance_erase;
        char[] _allegiance_text;
        bool _allegiance_dirty;
    }

private:
    enum sweep_interval = 5.seconds;
    enum claim_timeout = 10.seconds;
    // longer than a window plus the time RDP takes to give up on a silent peer, so a link that only passes handshakes backs off
    enum window_spacing = 60.seconds;
    enum beacon_grace = 5.seconds;

    struct ClaimAttempt
    {
        SyncPeer peer;
        ObjectRef!BaseInterface link_iface;
        InetAddress link_local;
        InetAddress link_remote;
        uint seq;
        bool sent;
        bool claimed;    // the session is established, or claimed again after a drop
        bool dropped;    // the session went down; only a new claim makes the attempt good again
        bool handover;   // target beacons un-adopted: the claim carries the fleet key
        MonoTime deadline;
        MonoTime next_window;   // a drop before this gets no new deadline

        bool expired(MonoTime now) const pure nothrow @nogc
            => peer !is null && !claimed && now >= deadline;
    }
    Map!(ulong, ClaimAttempt) _attempts;   // sessions this node dials (member -> authority)

    // A claim this authority sent over a session a member opened to it.
    struct IssuedClaim
    {
        SyncPeer peer;
        uint seq;
        bool acked;
        MonoTime sent_at;
    }
    Map!(ulong, IssuedClaim) _issued;

    MonoTime _next_sweep;

    ClaimAttempt* find_attempt(SyncPeer p, ulong* node_id = null)
    {
        foreach (kvp; _attempts[])
        {
            if (kvp.value.peer !is p)
                continue;
            if (node_id)
                *node_id = kvp.key;
            return &kvp.value();
        }
        return null;
    }

    void release_claimants()
    {
        foreach (ref c; _claimants[])
            c.peer.revoke_claim_time_authority();
        _claimants.clear();
    }

    static char[16] hex_id(ulong node_id)
    {
        char[16] id = void;
        format_uint(node_id, id[], 16, 16, '0');
        return id;
    }

    bool issue_claim(SyncPeer p, ulong node_id, MonoTime now, const(char)[] key)
    {
        char[64] auth = void;
        bool have_auth = false;
        if (_secret.length)
        {
            if (!p._remote_nonce_set)
                return false;   // the claim proves the key against their hello nonce
            have_auth = claim_auth(p._remote_nonce[], _cluster[], auth);
        }

        IssuedClaim* c = _issued.insert(node_id, IssuedClaim());
        c.peer = p;
        c.seq = get_module!SyncModule.alloc_seq();
        c.sent_at = now;
        encoder_for(p._encoder).encode_claim(p, c.seq, _cluster[], _priority, have_auth ? auth[] : null, key);
        return true;
    }

    // claim auth: hex(HMAC-SHA256(secret, member_nonce || cluster)). the nonce is fresh per
    // session, so a captured claim cannot replay; the secret never travels.
    bool claim_auth(const(ubyte)[] nonce, const(char)[] cluster, ref char[64] hex_out)
    {
        import urt.digest.hmac : hmac_init, hmac_update, hmac_finalise, HMACContext;
        import urt.digest.sha : SHA256Context;
        import urt.encoding : hex_encode;

        if (nonce.length != 16)
            return false;
        HMACContext!SHA256Context h;
        hmac_init(h, cast(const(ubyte)[])_secret[]);
        hmac_update(h, nonce);
        hmac_update(h, cluster);
        ubyte[32] mac = hmac_finalise(h);
        hex_encode(mac[], hex_out[]);
        return true;
    }

    static bool hmac_equal(const(char)[] a, const(char)[] b)
    {
        if (a.length != b.length)
            return false;
        ubyte diff = 0;
        foreach (i; 0 .. a.length)
            diff |= a[i] ^ b[i];
        return diff == 0;
    }

    // Fleet allegiance: {cluster, key} in conf/fleet.id beside node.id -- the piece of
    // peering state that persists outside startup.conf. Members write it at adoption;
    // an authority writes it when it mints the fleet key at first adoption.
    // TODO: micros without a filesystem need an NVS backing for this and node.id.

    void mint_fleet_key()
    {
        import urt.crypto.random : crypto_random_bytes;
        import urt.encoding : hex_encode;

        ubyte[32] key = void;
        crypto_random_bytes(key);
        char[64] hex = void;
        hex_encode(key[], hex[]);
        _secret = hex[].make_string();
        persist_allegiance();
        log.notice("minted the fleet key for cluster '", _cluster, "'");
    }

    void load_allegiance()
    {
        static if (has!"fs")
        {
            _allegiance_io.callback = &allegiance_loaded;
            _allegiance_unknown = true;
            load_file(_allegiance_io, fleet_id_file);
        }
    }

    void persist_allegiance()
    {
        static if (has!"fs")
        {
            if (_allegiance_io.pending || _allegiance_erase.pending)
            {
                _allegiance_dirty = true;
                return;
            }
            _allegiance_dirty = false;
            if (!_secret.length)
            {
                _allegiance_erase.callback = &allegiance_erased;
                delete_file(_allegiance_erase, fleet_id_file);
                return;
            }
            const(char)[] cluster = _allegiance_cluster.length ? _allegiance_cluster[] : _cluster[];
            _allegiance_text = cast(char[])alloc(cluster.length + _secret.length + 2);
            if (_allegiance_text)
            {
                _allegiance_text[0 .. cluster.length] = cluster[];
                _allegiance_text[cluster.length] = '\n';
                _allegiance_text[cluster.length + 1 .. $ - 1] = _secret[];
                _allegiance_text[$ - 1] = '\n';
                _allegiance_io.callback = &allegiance_saved;
                return save_file(_allegiance_io, fleet_id_file, _allegiance_text);
            }
            log.warning("couldn't persist fleet allegiance to ", fleet_id_file, "; adoption is ephemeral this boot");
        }
    }

    static if (has!"fs")
    {
        void allegiance_loaded(ref FileTransfer io)
        {
            allegiance_read(io.result, cast(const(char)[])io.data);
            free(io.data);
            io.data = null;
            if (_allegiance_dirty)
                persist_allegiance();
        }

        void allegiance_read(Result result, const(char)[] s)
        {
            if (!_allegiance_unknown)
                return;
            if (result)
            {
                String cluster, key;
                if (parse_allegiance(s, cluster, key))
                {
                    _secret = key;
                    _allegiance_cluster = cluster;
                }
                else
                    result = InternalResult.data_error;
            }
            if (result || missing(result))
            {
                _allegiance_unknown = false;
                if (_secret.length)
                    apply_announce_state();
            }
            else
                log.error("couldn't read fleet allegiance from ", fleet_id_file, "; claims are refused until /sync/peering reset");
        }

        void allegiance_saved(ref FileTransfer io)
        {
            free(_allegiance_text);
            _allegiance_text = null;
            if (!io.result)
                log.warning("couldn't persist fleet allegiance to ", fleet_id_file, "; adoption is ephemeral this boot");
            if (_allegiance_dirty)
                persist_allegiance();
        }

        void allegiance_erased(ref FileRequest)
        {
            if (_allegiance_dirty)
                persist_allegiance();
        }
    }

    void apply_peering_state()
    {
        apply_announce_state();

        if (!_enabled || _role != PeerRole.member)
        {
            foreach (kvp; _attempts[])
                teardown_attempt(kvp.value);
            _attempts.clear();
        }
        if (!_enabled || _role != PeerRole.authority)
        {
            Array!ulong fleet;
            foreach (kvp; _issued[])
                if (!kvp.value.peer || !kvp.value.peer.claim)
                    fleet ~= kvp.key;
            foreach (id; fleet[])
                _issued.remove(id);
        }
    }

    void apply_announce_state()
    {
        auto disco = get_module!SyncDiscoveryModule;
        disco.local_role = _enabled ? _role : PeerRole.none;
        disco.local_cluster = _cluster.length ? _cluster : _allegiance_cluster.length ? _allegiance_cluster : _adopted_cluster;
        disco.local_claimed = claimed;
        disco.local_adopted = _secret.length != 0;
    }

    static if (has!"rdp")
    {
        void start_session(ulong node_id, ref const Neighbor n, ref NeighborLink link)
        {
            char[16] id = hex_id(node_id);
            SyncPeer peer = Collection!SyncPeer().create(n.name[], ObjectFlags.dynamic);
            if (!peer)
                peer = Collection!SyncPeer().create(tconcat("auth-", id[]), ObjectFlags.dynamic);
            if (!peer)
            {
                log.warning("failed to create session peer for authority ", id[]);
                return;
            }
            BaseInterface link_iface = link.iface.get;
            EthernetStation station;
            if (link.remote.family == AddressFamily.ether)
                station = dyn_cast!EthernetStation(link_iface);
            InetAddress local = link.local;
            local.port = 0;
            RDPEndpoint* endpoint = rdp_open(&local, &link.remote, &peer.on_rdp_message, &peer.on_rdp_event, station);
            if (!endpoint)
            {
                log.warning("failed to create session transport for authority ", id[]);
                peer.destroy();
                return;
            }
            peer.adopt_rdp(endpoint, link.remote);
            peer.encoder(SyncEncoderKind.binary);
            peer.subscribe(&claim_peer_state);

            ClaimAttempt* a = node_id in _attempts;
            if (!a)
                a = _attempts.insert(node_id, ClaimAttempt());
            a.peer = peer;
            a.link_iface = link.iface;
            a.link_local = link.local;
            a.link_remote = link.remote;
            a.sent = false;
            a.claimed = false;
            a.handover = false;
            // the setup window: transport up and hellos exchanged; expiry demotes the link
            a.deadline = getTime() + claim_timeout;
            a.next_window = MonoTime();

            log.info("opening session to authority ", id[], " ('", n.name, "') at ", link.remote, " via ", link_iface ? link_iface.name[] : "ip");
        }
    }

    // Signal callbacks cannot destroy their source; update() reaps the attempt. A dialled RDP endpoint
    // reopens by itself, so a dropped session has until the deadline to be claimed again.
    void claim_peer_state(ActiveObject obj, StateSignal sig)
    {
        foreach (kvp; _attempts[])
        {
            ref a = kvp.value;
            if (a.peer !is obj)
                continue;
            if (sig == StateSignal.online)
            {
                if (a.dropped || a.expired(getTime()))
                    return;
                a.claimed = true;
                if (NeighborLink* l = attempt_link(kvp.key, a))
                {
                    l.failures = 0;
                    l.retry_at = MonoTime();
                }
            }
            else if (sig == StateSignal.offline)
                peer_detached(a.peer);      // shutdown can wait on commands; the claim does not
            else if (sig == StateSignal.destroyed)
            {
                a.peer = null;
                a.dropped = true;
            }
            return;
        }
    }

    // update() reaps a failed attempt, and no claim is accepted on one it has yet to reach
    bool failed(ulong node_id, ref const ClaimAttempt a, MonoTime now)
        => a.expired(now) || (a.dropped && unrecoverable(node_id, a));

    // the peer or its link was taken away, so the session has nothing to reopen on
    bool unrecoverable(ulong node_id, ref const ClaimAttempt a)
    {
        if (!a.peer || a.peer.disabled || !attempt_link(node_id, a))
            return true;
        if (a.link_iface == ObjectRef!BaseInterface())
            return false;
        const(BaseInterface) iface = a.link_iface.get;
        return !iface || iface.disabled;
    }

    // the attempt stays subscribed while it holds the peer, so a destroy it did not start nulls the peer
    void teardown_attempt(ref ClaimAttempt a)
    {
        if (a.peer)
        {
            a.peer.unsubscribe(&claim_peer_state);
            a.peer.destroy();
            a.peer = null;
        }
        a.sent = false;
        a.claimed = false;
        a.dropped = false;
    }

    // the link the attempt went through, if the neighbour still lists it
    NeighborLink* attempt_link(ulong node_id, ref const ClaimAttempt a)
    {
        Neighbor* n = node_id in get_module!SyncDiscoveryModule.neighbors;
        if (!n)
            return null;
        foreach (ref l; n.links[])
        {
            if (l.is_link(a.link_iface, a.link_local, a.link_remote))
                return &l;
        }
        return null;
    }

    void fail_attempt(ulong node_id, ref ClaimAttempt a)
    {
        import urt.util : min;

        teardown_attempt(a);
        if (NeighborLink* l = attempt_link(node_id, a))
        {
            if (l.failures < 8)
                ++l.failures;
            l.retry_at = getTime() + seconds(min(30 << (l.failures - 1), 600));
        }
    }
}


private bool parse_allegiance(const(char)[] s, out String cluster, out String key)
{
    size_t lf;
    while (lf < s.length && s[lf] != '\n')
        ++lf;
    if (s.length < lf + 3 || s[$ - 1] != '\n')
        return false;
    const(char)[] c = s[0 .. lf];
    const(char)[] k = s[lf + 1 .. $ - 1];
    if (c.length > MaxStringLen || k.length > MaxStringLen)
        return false;
    foreach (ch; k)
    {
        if (ch == '\n')
            return false;
    }
    key = k.make_string();
    if (c.length)
        cluster = c.make_string();
    return key.length == k.length && cluster.length == c.length;
}


unittest
{
    import urt.mem;

    {
        String cluster, key;
        assert(parse_allegiance("home\nabc\n", cluster, key) && cluster[] == "home" && key[] == "abc");
        assert(parse_allegiance("\nabc\n", cluster, key) && !cluster.length && key[] == "abc");
        assert(!parse_allegiance("home\nabc", cluster, key));
        assert(!parse_allegiance("home\n\n", cluster, key));
        assert(!parse_allegiance("home\n", cluster, key));
        assert(!parse_allegiance("home\nabc\nx\n", cluster, key));
        assert(!parse_allegiance("", cluster, key));
        assert(parse_allegiance(" home \n a\"b \n", cluster, key) && cluster[] == " home " && key[] == " a\"b ");
        assert(parse_allegiance("home\r\nabc\r\n", cluster, key) && cluster[] == "home\r" && key[] == "abc\r");
        assert(!parse_allegiance("\"a\nb\"\nabc\n", cluster, key));
        assert(!parse_allegiance("home\nabc\n \n", cluster, key));
        static char[MaxStringLen + 4] big;
        big[] = 'k';
        big[0] = '\n';
        big[$ - 1] = '\n';
        assert(!parse_allegiance(big[], cluster, key));
        big[0] = 'c';
        big[$ - 3] = '\n';
        assert(!parse_allegiance(big[], cluster, key));
    }

    {
        static class Peer : SyncPeer
        {
        nothrow @nogc:

            ~this() {}
            this(CID id)
            {
                super(id);
                _state = State.running;
                _remote_node_id = 0xA;
                _remote_role = PeerRole.member;
            }
            void set_live(bool v) { _state = v ? State.running : State.disabled; }
        }

        SyncPeeringModule m;
        m.pre_init();
        static struct Delegation
        {
        nothrow @nogc:
            SyncPeer peer;
            void record(SyncPeer value) { peer = value; }
        }
        Delegation delegated;
        m.test_arm_delegation = &delegated.record;
        Peer old_peer = alloc!Peer(CID(1));
        scope(exit)
        {
            old_peer.set_live(false);
            free(old_peer);
        }
        Peer replacement = alloc!Peer(CID(2));
        scope(exit) free(replacement);

        MonoTime now = MonoTime() + 100.seconds;
        m._issued.insert(0xA, SyncPeeringModule.IssuedClaim(replacement, 42, false, now));
        foreach (i; 0 .. 3)
        {
            m.prune_issued();
            m.claim_over(old_peer, now + i.seconds);
            m.claim_over(replacement, now + i.seconds);
        }
        assert((0xA in m._issued).peer is replacement);
        assert((0xA in m._issued).seq == 42 && (0xA in m._issued).sent_at == now);
        assert(!m.claim_response(old_peer, 42, true, null, null));
        assert(!m.claim_response(replacement, 41, true, null, null));
        assert(delegated.peer is null);
        m.peer_detached(old_peer);
        assert((0xA in m._issued) !is null);
        assert(m.claim_response(replacement, 42, true, null, null));
        assert(delegated.peer is replacement && (0xA in m._issued).acked);
        assert(!m.claim_response(replacement, 42, true, null, null));
        m.claim_over(replacement, now + 4.seconds);
        m.claim_over(old_peer, now + 4.seconds);
        assert((0xA in m._issued).peer is replacement && (0xA in m._issued).acked);

        replacement.set_live(false);
        m.prune_issued();
        assert((0xA in m._issued) is null);
        m._issued.insert(0xA, SyncPeeringModule.IssuedClaim(old_peer, 43));
        m.peer_detached(replacement);
        assert(!m.claim_response(replacement, 42, true, null, null));
        assert(m.claim_response(old_peer, 43, false, "access_denied", null));
        assert((0xA in m._issued) is null);

        old_peer._remote_role = PeerRole.authority;
        m.claim_sibling(old_peer, now);
        assert((0xA in m._issued) is null);
        old_peer._remote_role = PeerRole.member;
        m._issued.insert(0xA, SyncPeeringModule.IssuedClaim(old_peer, 44));
        m.claim_sibling(old_peer, now);
        assert((0xA in m._issued).seq == 44);
    }

    {
        SyncPeeringModule.ClaimAttempt a;
        MonoTime t0 = MonoTime() + 100.seconds;
        a.deadline = t0 + 10.seconds;
        assert(!a.expired(t0 + 11.seconds));

        a.peer = alloc!SyncPeer(CID(1));
        scope(exit) free(a.peer);
        assert(!a.expired(t0));
        assert(a.expired(t0 + 11.seconds));

        a.sent = true;
        assert(a.expired(t0 + 11.seconds));

        a.claimed = true;
        assert(!a.expired(t0 + 11.seconds));
    }

    {
        SyncPeeringModule* m = alloc!SyncPeeringModule();
        m.pre_init();
        scope(exit) free(m);
        SyncPeer p1 = alloc!SyncPeer(CID(1));
        scope(exit) free(p1);
        SyncPeer p2 = alloc!SyncPeer(CID(2));
        scope(exit) free(p2);

        m._issued.insert(0xA, SyncPeeringModule.IssuedClaim(p1, 1));
        m._issued.insert(0xB, SyncPeeringModule.IssuedClaim(p2, 2));

        m.peer_detached(p1);
        assert((0xA in m._issued) is null);
        assert((0xB in m._issued) && (0xB in m._issued).peer is p2);

        m.peer_detached(p1);
        assert(m._issued.length == 1);
    }

    // a claimed peer destroyed from outside (/sync/peer/remove) signals offline, then destroyed; teardown destroys nothing
    {
        SyncPeeringModule* m = alloc!SyncPeeringModule();
        m.pre_init();
        scope(exit) free(m);
        SyncPeer p = Collection!SyncPeer().create("peering-test-removed");
        SyncPeeringModule.ClaimAttempt* a = m._attempts.insert(0xA, SyncPeeringModule.ClaimAttempt());
        a.peer = p;
        a.claimed = true;
        p.subscribe(&m.claim_peer_state);

        p.set_remote_state(StateSignal.online);
        p.set_remote_state(StateSignal.destroyed);
        assert(a.dropped && a.peer is null);
        m.teardown_attempt(*a);
        assert(a.peer is null && !a.dropped);
        m._attempts.remove(0xA);
    }

    // a claimed peer that goes offline on its own is held, and teardown unsubscribes and destroys it once
    {
        SyncPeeringModule* m = alloc!SyncPeeringModule();
        m.pre_init();
        scope(exit) free(m);
        SyncPeer p = Collection!SyncPeer().create("peering-test-offline");
        SyncPeeringModule.ClaimAttempt* a = m._attempts.insert(0xA, SyncPeeringModule.ClaimAttempt());
        a.peer = p;
        a.claimed = true;
        p.subscribe(&m.claim_peer_state);

        p.set_remote_state(StateSignal.online);
        p.set_remote_state(StateSignal.offline);
        assert(a.dropped && a.peer is p);
        m.teardown_attempt(*a);
        assert(a.peer is null && !a.dropped);
        m._attempts.remove(0xA);
    }
    foreach (_; 0 .. 4)
        Collection!SyncPeer().update_all();
}

// a claimed member's session drops and RDP reopens it: one window to be claimed again, then the backoff
static if (has!"rdp") unittest
{
    import manager.sync : InboundCmd;
    import manager.sync.binary_encoder : BinaryEncoder;
    import manager.sync.encoder : g_encoders;
    import router.iface.bridge : BridgeInterface;
    import router.iface.endpoint : UDPReceiveInfo;
    import router.iface.packet : PCP;
    import router.iface.rdp : RDPEvent;

    static struct Rig
    {
    nothrow @nogc:
        enum ulong authority = 0xA;

        struct Datagram
        {
            RDPEndpoint* to;
            InetAddress from;
            Array!ubyte bytes;
        }

        SyncPeeringModule* mod;
        BridgeInterface link;
        SyncPeer peer;
        RDPEndpoint* near;
        RDPEndpoint* far;
        InetAddress near_addr;
        InetAddress far_addr;
        Array!Datagram queue;
        bool severed;

        void carry(RDPEndpoint* from, const(ubyte)[] frame, ref const InetAddress)
        {
            if (severed)
                return;
            Datagram d;
            d.to = from is near ? far : near;
            d.from = from is near ? near_addr : far_addr;
            d.bytes ~= frame;
            queue ~= d.move;
        }

        void far_message(RDPEndpoint*, const(void)[], PCP, ref UDPReceiveInfo) {}
        void far_event(RDPEndpoint*, ref const InetAddress, RDPEvent) {}

        ref SyncPeeringModule.ClaimAttempt attempt()
            => *(authority in mod._attempts);

        ref NeighborLink path()
            => (authority in get_module!SyncDiscoveryModule.neighbors).links[0];

        void dial()
        {
            MonoTime now = getTime();
            mod = get_module!SyncPeeringModule;
            mod._enabled = true;
            mod._role = PeerRole.member;
            link = Collection!BridgeInterface().create("peering-test-link");
            near_addr = InetAddress(link.mac.b, 4001);
            far_addr = InetAddress(link.mac.b, 4002);

            Neighbor* n = get_module!SyncDiscoveryModule.neighbors.insert(authority, Neighbor(authority));
            n.role = PeerRole.authority;
            n.touch_link(link, near_addr, far_addr, now);

            peer = Collection!SyncPeer().create("peering-test-redial", ObjectFlags.dynamic);
            near = rdp_open(&near_addr, &far_addr, &peer.on_rdp_message, &peer.on_rdp_event, link);
            far = rdp_open(&far_addr, null, &far_message, &far_event, link);
            assert(near && far);
            near._test_wire = &carry;
            far._test_wire = &carry;
            peer.adopt_rdp(near, far_addr);
            peer.subscribe(&mod.claim_peer_state);

            SyncPeeringModule.ClaimAttempt* a = mod._attempts.insert(authority, SyncPeeringModule.ClaimAttempt());
            a.peer = peer;
            a.link_iface = link;
            a.link_local = near_addr;
            a.link_remote = far_addr;
            a.deadline = now + SyncPeeringModule.claim_timeout;

            near.close_session(far_addr, false);    // the first open went out before the wire was in place
            settle();
            assert(peer.running);
        }

        // the dial, claimed by the authority
        void open()
        {
            dial();
            claim();
            pass();
            assert(attempt.claimed && mod.claimed);
        }

        void close()
        {
            mod._enabled = false;
            mod._role = PeerRole.none;
            mod.apply_peering_state();
            mod._next_sweep = MonoTime();
            assert(!mod.claimed && mod._attempts.empty);
            get_module!SyncDiscoveryModule.neighbors.remove(authority);
            foreach (_; 0 .. 4)
                Collection!SyncPeer().update_all();
            far.close();
            if (link)
                remove_link();
            queue.clear();
        }

        void remove_link()
        {
            link.destroy();
            Collection!BridgeInterface().table.free_pending();
            link = null;
        }

        void settle()
        {
            foreach (_; 0 .. 6)
            {
                while (!queue.empty)
                {
                    Datagram d = queue.pop_front();
                    UDPReceiveInfo info;
                    info.source = d.from;
                    d.to.test_deliver(d.bytes[], info);
                }
                Collection!SyncPeer().update_all();
            }
        }

        void claim()
        {
            peer._remote_node_id = authority;
            peer._remote_role = PeerRole.authority;
            mod.handle_claim(peer, 1, "home", 100, null, null);
        }

        // the agent's update, with its sweep due
        void pass()
        {
            mod._next_sweep = MonoTime();
            mod.update();
        }

        void drop()
        {
            far.close_session(near_addr);
            settle();
        }

        void check_backed_off()
        {
            assert(!attempt.peer && !mod.claimed);
            assert(path.failures == 1 && path.retry_at > getTime(), "the link is demoted");
        }
    }

    auto saved_encoders = g_encoders;
    BinaryEncoder binary = alloc!BinaryEncoder(get_module!SyncModule);
    g_encoders[SyncEncoderKind.binary] = binary;
    scope(exit)
    {
        g_encoders = saved_encoders;
        free(binary);
    }

    // a claim on the reopened session keeps the attempt: no second dial, no backoff
    {
        Rig rig;
        rig.open();
        scope(exit) rig.close();
        rig.drop();
        rig.pass();
        assert(rig.attempt.peer is rig.peer, "the reopened session is not reaped");
        assert(rig.peer.running && !rig.attempt.claimed && !rig.mod.claimed && !rig.peer.time_authority, "a session is not a claim");
        rig.pass();
        assert(!rig.attempt.claimed);
        rig.claim();
        rig.pass();
        assert(rig.attempt.peer is rig.peer && rig.attempt.claimed && rig.mod.claimed && rig.peer.time_authority);
        assert(rig.path.failures == 0 && rig.path.retry_at == MonoTime());
    }

    // the claim goes with the session, though a command still holds the peer in shutdown
    {
        Rig rig;
        rig.open();
        scope(exit) rig.close();
        InboundCmd held;
        rig.peer._commands ~= &held;
        rig.drop();
        assert(!rig.mod.claimed && !rig.peer.time_authority);
        rig.peer._commands.clear();
    }

    // no return: the deadline, then the backoff
    {
        Rig rig;
        rig.open();
        scope(exit) rig.close();
        rig.severed = true;
        rig.near.close_session(rig.far_addr);
        rig.settle();
        rig.pass();
        assert(rig.attempt.peer is rig.peer && !rig.peer.running && rig.attempt.deadline > getTime());
        rig.attempt.deadline = getTime();
        rig.pass();
        rig.check_backed_off();
    }

    // a session that comes back unclaimed does not outlast the deadline
    {
        Rig rig;
        rig.open();
        scope(exit) rig.close();
        rig.drop();
        rig.attempt.deadline = getTime();
        rig.pass();
        rig.check_backed_off();
    }

    // a claim dispatched past the deadline is refused before the agent's update notices the expiry
    {
        Rig rig;
        rig.open();
        scope(exit) rig.close();
        rig.drop();
        rig.attempt.deadline = getTime();
        rig.claim();
        assert(!rig.mod.claimed && !rig.peer.time_authority && !rig.mod._adopted_cluster.length);
        rig.pass();
        rig.check_backed_off();
    }

    // a claim dispatched in time counts, though the update runs past the deadline
    {
        Rig rig;
        rig.open();
        scope(exit) rig.close();
        rig.drop();
        rig.claim();
        rig.attempt.deadline = getTime();
        rig.pass();
        assert(rig.attempt.peer is rig.peer && rig.mod.claimed && rig.peer.time_authority);
        assert(rig.path.failures == 0);
    }

    // no update need run between the first claim and the drop, and a session that fails in startup detaches without going offline
    foreach (starting; 0 .. 2)
    {
        Rig rig;
        rig.dial();
        scope(exit) rig.close();
        rig.claim();
        rig.attempt.deadline = getTime();
        if (starting)
            rig.mod.peer_detached(rig.peer);
        else
            rig.drop();
        assert(!rig.mod.claimed && !rig.peer.time_authority);
        rig.pass();
        assert(rig.attempt.peer is rig.peer && !rig.attempt.claimed && rig.attempt.deadline > getTime());
        rig.claim();
        rig.pass();
        assert(rig.attempt.claimed && rig.mod.claimed);
    }

    // a session that was never claimed earns no window
    {
        Rig rig;
        rig.dial();
        scope(exit) rig.close();
        rig.pass();
        rig.attempt.deadline = getTime();
        rig.pass();
        assert(rig.attempt.peer is rig.peer, "established in time");
        rig.drop();
        rig.pass();
        rig.check_backed_off();
    }

    // drops share one deadline whether or not a claim came between them, and past it a drop backs off at once
    {
        Rig rig;
        rig.open();
        scope(exit) rig.close();
        rig.attempt.deadline = getTime();
        rig.drop();
        rig.pass();
        MonoTime deadline = rig.attempt.deadline;
        assert(deadline > getTime(), "a drop long after the dial opens a window");
        rig.drop();
        rig.pass();
        assert(rig.attempt.deadline == deadline);
        rig.claim();
        rig.pass();
        assert(rig.attempt.claimed);
        rig.drop();
        rig.pass();
        assert(rig.attempt.peer is rig.peer && rig.attempt.deadline == deadline);
        rig.claim();
        rig.pass();
        assert(rig.attempt.claimed);

        rig.attempt.deadline = getTime();
        rig.pass();
        assert(rig.attempt.claimed && rig.mod.claimed);
        rig.drop();
        rig.pass();
        rig.check_backed_off();
        assert(rig.attempt.next_window > getTime());

        rig.path.retry_at = MonoTime();
        rig.pass();
        assert(rig.attempt.peer && rig.attempt.next_window == MonoTime(), "the next dial starts afresh");
    }

    // a claim that has held earns another window
    {
        Rig rig;
        rig.open();
        scope(exit) rig.close();
        rig.drop();
        rig.claim();
        rig.pass();
        rig.attempt.deadline = getTime();
        rig.attempt.next_window = getTime();
        rig.drop();
        rig.pass();
        assert(rig.attempt.peer is rig.peer && rig.attempt.deadline > getTime());
    }

    // disabling the peer, destroying it, its link going or being disabled and a role change each end the window at once
    foreach (how; 0 .. 6)
    {
        Rig rig;
        rig.open();
        scope(exit) rig.close();
        rig.drop();
        rig.pass();
        assert(rig.attempt.peer is rig.peer);
        final switch (how)
        {
            case 0:
                rig.peer.disabled(true);
                break;
            case 1:
                rig.peer.destroy();
                foreach (_; 0 .. 2)
                    Collection!SyncPeer().update_all();
                break;
            case 2:
                rig.remove_link();
                break;
            case 3:
                (Rig.authority in get_module!SyncDiscoveryModule.neighbors).links.clear();
                break;
            case 4:
                rig.link.disabled(true);
                break;
            case 5:
                rig.mod._role = PeerRole.none;
                rig.mod.apply_peering_state();
                assert(rig.mod._attempts.empty);
                continue;
        }
        if (how != 1)
        {
            rig.claim();
            assert(!rig.mod.claimed && !rig.peer.time_authority && !rig.mod._adopted_cluster.length, "a claim ahead of the update is refused");
        }
        rig.pass();
        if (how == 3)
            assert(!rig.attempt.peer);
        else
            rig.check_backed_off();
    }

    // disabling a claimed peer opens no window
    {
        Rig rig;
        rig.open();
        scope(exit) rig.close();
        rig.peer.disabled(true);
        rig.pass();
        rig.check_backed_off();
    }
}
