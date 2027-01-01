module manager.sync.ws_server;

version (websocket):

// WebSocketSyncServer - binds a URI on an HTTPServer and spawns one SyncPeer
// per accepted WebSocket connection. Each peer's transport is the WebSocket
// itself (now a BaseInterface emitting raw packets); the encoder is whatever
// kind this server was configured with (JSON by default).
//
// Peers are destroyed when their WebSocket transport dies, either via the
// client disconnecting (ObjectRef detaches) or shutdown.

import urt.array;
import urt.lifetime;
import urt.log;
import urt.mem.temp : tconcat;
import urt.meta : AliasSeq;
import urt.string;

import manager;
import manager.base;
import manager.collection;
import manager.sync.encoder;
import manager.sync.peer;

import router.iface;

import protocol.http.server;
import protocol.http.websocket;


nothrow @nogc:


alias log = Log!"sync.ws-server";


final class WebSocketSyncServer : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("http-server", http_server),
                                 Prop!("uri",         uri),
                                 Prop!("encoder",     encoder));
nothrow @nogc:

    ~this() {}

    enum type_name = "sync-ws";
    enum path = "/sync/ws-server";
    enum collection_id = CollectionType.sync_ws_server;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!WebSocketSyncServer, id, flags);
    }

    // Properties

    final inout(HTTPServer) http_server() inout pure
        => _http_server;
    final void http_server(HTTPServer value)
    {
        if (_http_server is value)
            return;
        _http_server = value;
        mark_set!(typeof(this), "http-server")();
        restart();
    }

    final const(char)[] uri() const pure
        => _uri[];
    final void uri(const(char)[] value)
    {
        if (_uri[] == value)
            return;
        _uri = value.make_string();
        mark_set!(typeof(this), "uri")();
        restart();
    }

    final SyncEncoderKind encoder() const pure
        => _encoder;
    final void encoder(SyncEncoderKind value)
    {
        if (_encoder == value)
            return;
        _encoder = value;
        mark_set!(typeof(this), "encoder")();
        restart();
    }

protected:

    override bool validate() const pure
        => _http_server !is null
        && _uri.length > 0;

    override CompletionStatus startup()
    {
        if (_ws_server)
        {
            if (_ws_server.running)
                return CompletionStatus.complete;
            write_status();
            return CompletionStatus.continue_;
        }

        _ws_server = Collection!WebSocketServer().create(tconcat(name[], "-ws"), ObjectFlags.dynamic);
        if (!_ws_server)
            return CompletionStatus.error;

        _ws_server.http_server(_http_server);
        _ws_server.uri(_uri[]);
        _ws_server.set_connection_callback(&on_ws_connect);
        _ws_server.subscribe(&on_ws_server_state);

        return CompletionStatus.continue_;
    }

    override const(char)[] status_detail() const pure
        => _state == State.starting && _ws_server ? _ws_server.status_message() : null;

    override CompletionStatus shutdown()
    {
        sweep_peers(true);

        if (_ws_server)
        {
            _ws_server.unsubscribe(&on_ws_server_state);
            _ws_server.destroy();
            _ws_server = null;
        }

        return CompletionStatus.complete;
    }

    override void update()
    {
        sweep_peers(false);
    }

private:
    ObjectRef!HTTPServer _http_server;
    String               _uri;
    SyncEncoderKind      _encoder = SyncEncoderKind.json;
    WebSocketServer      _ws_server;
    Array!SyncPeer       _peers;
    uint                 _next_conn_id;

    void on_ws_server_state(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.online)
            return;
        if (signal == StateSignal.destroyed)
            _ws_server = null;
        restart_deferred();
    }

    void on_ws_connect(WebSocket ws, void*)
    {
        const(char)[] peer_name = tconcat(name[], ++_next_conn_id);
        SyncPeer peer = Collection!SyncPeer().create(peer_name, ObjectFlags.dynamic);
        if (!peer)
        {
            log.warning("failed to create sync peer for new connection");
            return;
        }
        peer.transport(ws);
        peer.encoder(_encoder);
        peer.subscribe_transport();
        peer.subscribe(&on_peer_state);
        _peers ~= peer;

        debug log.info("client connected -> ", peer.name[]);
    }

    void sweep_peers(bool all)
    {
        size_t i = 0;
        while (i < _peers.length)
        {
            SyncPeer peer = _peers[i];
            if (all || peer.transport is null || peer.disabled)
            {
                debug log.info("removing peer ", peer.name[]);
                BaseInterface t = peer.transport;
                peer.destroy();   // on_peer_state drops the entry
                if (t)
                    t.destroy();  // the per-connection socket serves only this session
            }
            else
                ++i;
        }
    }

    // whoever destroys a spawned peer (our sweep, session reconciliation), the table follows
    void on_peer_state(ActiveObject peer, StateSignal signal)
    {
        if (signal != StateSignal.destroyed)
            return;
        foreach (i, p; _peers[])
        {
            if (p is peer)
            {
                _peers.remove(i);
                return;
            }
        }
    }
}
