module manager.sync.ws_server;

version (websocket):

// WebSocketSyncServer - binds a URI on an HTTPServer and spawns one SyncPeer
// per accepted WebSocket connection. Each peer's transport is the WebSocket
// itself (now a BaseInterface emitting raw packets); the encoder is whatever
// kind this server was configured with (JSON by default).
//
// A peer and its WebSocket end together, whichever goes first, and with the
// server.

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
        _ws_server = Collection!WebSocketServer().create(tconcat(name[], "-ws"), ObjectFlags.dynamic);
        if (!_ws_server)
            return CompletionStatus.error;

        _ws_server.http_server(_http_server);
        _ws_server.uri(_uri[]);
        _ws_server.set_connection_callback(&on_ws_connect);

        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        sweep_peers(true);

        if (_ws_server)
        {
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
    Array!Spawned        _peers;
    uint                 _next_conn_id;

    struct Spawned
    {
        SyncPeer peer;      // null once destroyed; the sweep then ends its socket
        ObjectRef!WebSocket socket;
    }

    void on_ws_connect(WebSocket ws, void*)
    {
        const(char)[] peer_name = tconcat(name[], ++_next_conn_id);
        SyncPeer peer = Collection!SyncPeer().create(peer_name, ObjectFlags.dynamic);
        if (peer)
        {
            peer.transport(ws);
            peer.encoder(_encoder);
        }
        // unheard, the client's first frames would be lost, so it is turned away to dial again
        if (!peer || !peer.open_session())
        {
            log.warning("failed to open a sync peer for new connection");
            if (peer)
                peer.destroy();
            ws.destroy();
            return;
        }
        peer.subscribe(&on_peer_state);
        _peers ~= Spawned(peer, ObjectRef!WebSocket(ws));

        debug log.info("client connected -> ", peer.name[]);
    }

    void sweep_peers(bool all)
    {
        size_t i = 0;
        while (i < _peers.length)
        {
            ref Spawned s = _peers[i];
            if (s.peer && (all || !s.socket || s.peer.disabled))
            {
                debug log.info("removing peer ", s.peer.name[]);
                s.peer.destroy();
            }
            if (s.peer)
            {
                ++i;
                continue;
            }
            if (WebSocket ws = s.socket)
                ws.destroy();
            _peers.remove(i);
        }
    }

    // a peer may be destroyed from a frame its own socket is delivering, so the socket waits for the sweep
    void on_peer_state(ActiveObject peer, StateSignal signal)
    {
        if (signal != StateSignal.destroyed)
            return;
        foreach (ref s; _peers[])
            if (s.peer is peer)
                s.peer = null;
    }
}


unittest
{
    import router.iface.rdp : g_test_no_endpoint;

    WebSocketSyncServer server = Collection!WebSocketSyncServer().create("ws-sync-test");
    WebSocket accept(const(char)[] name)
    {
        WebSocket ws = Collection!WebSocket().create(name, cast(ObjectFlags)(ObjectFlags.dynamic | ObjectFlags.temporary));
        server.on_ws_connect(ws, null);
        return ws;
    }
    static ObjectRef!SyncPeer spawned(uint n)
        => ObjectRef!SyncPeer(Collection!SyncPeer().get(tconcat("ws-sync-test", n)));

    ObjectRef!WebSocket[4] sockets;
    ObjectRef!SyncPeer[4] peers;
    static immutable string[4] names = ["ws-sync-a", "ws-sync-b", "ws-sync-c", "ws-sync-d"];
    foreach (i; 0 .. 4)
    {
        sockets[i] = accept(names[i]);
        peers[i] = spawned(i + 1);
        assert(peers[i].get && peers[i].transport is sockets[i].get);
    }

    // a peer removed from outside, a disabled one and a dropped socket each take the other half with them
    peers[0].destroy();
    peers[1].disabled(true);
    sockets[2].destroy();
    server.sweep_peers(false);
    foreach (i; 0 .. 3)
        assert(!sockets[i].get && !peers[i].get, "the socket and its session end together");
    assert(sockets[3].get && peers[3].get);

    // and the server's own end takes the rest, a socket whose peer has just gone among them
    sockets[0] = accept("ws-sync-e");
    peers[0] = spawned(5);
    peers[0].destroy();
    server.shutdown();
    assert(!sockets[0].get && !sockets[3].get && !peers[3].get);

    // a session that cannot listen from the start takes its socket with it, and the next connection is served
    g_test_no_endpoint = true;
    sockets[0] = accept("ws-sync-f");
    g_test_no_endpoint = false;
    assert(!sockets[0].get && server._peers.empty && !spawned(6).get);
    sockets[0] = accept("ws-sync-g");
    peers[0] = spawned(7);
    assert(server._peers.length == 1 && peers[0].get && peers[0].transport is sockets[0].get);
    server.shutdown();
    assert(!sockets[0].get && !peers[0].get);

    server.destroy();
    Collection!SyncPeer().table.free_pending();
    Collection!WebSocket().table.free_pending();
    Collection!WebSocketSyncServer().table.free_pending();
}
