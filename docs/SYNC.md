# Sync

Sync is the channel between OpenWatt nodes. One node mirrors another's objects and data model,
drives its console, taps its logs and disciplines its clock, over whatever link joins them. This
document is the specification of that channel as built: what a session is, what travels on it, and
what a link must provide to carry it. [PEERING.md](PEERING.md) describes how nodes find each other
and form sessions without being hand-wired; [CLI.md](CLI.md) is the console reference for every
command named here.

## Principles

1. **Identity is the name; ids never travel.** CIDs, EIDs, format ids and collection ordinals are
   process-local and build-sensitive. The wire carries names, paths and session handles.
2. **Knowledge is pushed, never requested.** A name binds to a handle once; a format or an enum
   dictionary is pushed before the first frame that cites it. There is no request verb for schema:
   if you hold a reference, you were already sent its definition.
3. **An introduction answers every question it provokes.** Path, schema reference, ownership and
   current value travel together, because each omission would stimulate the follow-up request
   principle 2 forbids. A live subscription's current value travels in the feed that follows the
   introduction, unrequested.
4. **Every verb family is optional and negotiated.** Capability is a build-time property, so it is
   declared in `hello`, and an unsupported verb is answered `err {code:"unsupported"}`, never
   dropped.

## Peers and transports

A session is a `/sync/peer`. It binds to a link one of two ways, the last set winning:
`transport=<interface>` takes an interface that delivers raw frames reliably and in order (a
WebSocket, `/interface/xram`, a `reliable=yes` UDP interface), and a peer on any other interface
fails to start; `remote=<address>:<port>` (`ip:port`, `[ipv6]:port` or `[mac]:port`, port required)
opens an RDP session the peer owns. `encoder=json|binary` selects the wire encoding, and
`time-authority=yes` designates the remote as this node's clock source by hand.

A session runs while its transport's link is up: a link that drops restarts it, and the next
session opens when the link returns. Frames that arrive between sessions wait for the next one's
`hello`, so a remote that speaks first loses nothing. Each side sends its HELLO without waiting,
but automatic object introductions wait until a valid inbound Sync message proves the remote is
receiving. A subscription also releases the barrier, preserving clients that do not send HELLO.
The early handshake intake remains necessary for WebSocket and xram frames that can arrive before
the local startup pass.

Listeners spawn peers. `/sync/udp-server` owns one listening RDP endpoint per selected local
endpoint and spawns a dynamic peer for each session a remote opens; the peer is destroyed when its
session closes, which an idle session's probe detects when the remote vanishes. `/sync/ws-server` binds a
`uri=` on an HTTP server and spawns one peer per accepted WebSocket, destroyed when the socket
closes. Every discovery domain owns a dynamic, temporary UDP server as its exclusive child, which
listens on the domain's `sync-port` (default 4827) at its addresses and interfaces only while this
node is an authority; announcements keep their own socket on the discovery port (4826) and carry
the sync port while the listener is open, so a member dials the beacon's address on the port it
announced, and a beacon without one is not dialable. An authority beaconing no sync port is
logged once per link: it runs firmware from before sync moved onto RDP, which neither dials nor
answers an RDP session, or its listener does not serve that link. A refused session hears nothing, and the
opener's handshake backoff paces its retries. Spawned peers are
`dynamic` instances of `/sync/peer`, named after the remote node once its `hello` identifies it.
Builds without RDP (`WITHOUT=rdp`) have no `remote=`, no UDP server and no dialling
member; they sync over WebSocket and shared memory.

Two encoders share one verb space. JSON is the browser-facing form (`ws-server` defaults to it);
binary is the compact form (`/sync/peer` and `udp-server` default to it), packing many handles per
tick where JSON favours a frame per element.

## Sessions

`hello` is the first frame in each direction: protocol version, capability bits, `max_frame`,
node-id, role and a fresh 16-byte nonce for peering, then `segment`. It has a fixed size of about 40
bytes, so it fits every link but raw CAN; a peer that cannot fit it fails to start rather than run
without a handshake. The hostname and cluster follow in `identity`, the next frame.
Capability names the verb families this build serves: `objects` (the object mirror), `model` (the
data-model plane), `console`, `logs`, `time`, `console_session` and `templates`.
Value and log messages travel bundled, several to a frame, handled in order: on the JSON encoder a
JSON array of messages, on the binary encoder one `val` or `log` verb whose records follow one
another until the frame ends. A read's `val`s bundle on the control plane like a feed's on its
own queue. A bundle holds one queue's messages, fills up to a page or the
segment, whichever is smaller, and closes before any other frame, so a value never overtakes the
frame that introduced or unbound its handle. A bundle the transport refuses is kept and sent first
once there is room.
`max_frame` is the largest message the sender takes and `segment` the largest frame it takes in one
message: its transport's `actual-mtu`, or over an RDP session the session's message limit (at most
1200 bytes).
`max_frame` is the receiver's reassembly budget, 64 KiB (8 KiB on tiny targets) and never less than
its `segment`. Each side sends no frame larger than the smaller of its own segment and the remote's
`segment`. A hello
advertising either limit below 32 bytes, less than hello itself, restarts the session, and so does
a send limit that falls below it while a fragmented message is pending.

A binary message that does not fit is sent as `fragment` frames: a flags byte (`first` on the first,
`more` on all but the last) and the next slice of the encoded message. Reassembly relies on the
control plane being ordered and free of duplicates, so a fragment carries no id or offset; the
receiver appends until the last and dispatches the whole message. A sender checks the whole message
against the remote's `max_frame` before the first fragment, and keeps one fragmented message pending at a time,
submitting fragments as the control window or the transport has room. While it is pending, other
control messages wait behind it in order, up to 16 frames and 4,096 payload bytes, so two messages never
interleave; one past that bound resets the session. Values wait in their producers and logs still flow.
A message over the budget, or in JSON, is refused and logged, and the session
stands. A malformed fragment, a reassembly over the budget or a fragment nested in a fragment resets
the session; hello is never fragmented.

A `val` block carries the records the send limit holds, and the producer resumes after the last
record an accepted frame carried. A single record larger than any message the peer takes goes as an
empty `val` block whose `lost` counts it, so the series moves on and the receiver knows. The console
relay still sends output in 8 KB messages, which travel as fragments over a narrow link.

Session handles name everything addressable. The introducer allocates them, dense and ascending,
session-scoped and never reused; the low bit says who allocated the handle relative to the frame's
sender, so both directions share one space without a negotiation. A handle is an `EID` underneath,
`(container, element index)` with index 0 denoting the container itself, so devices, objects and
elements share the one handle space. Handle resolution is a peer responsibility, never an
encoder's: encoders ask the peer to map handle to node and back, which is the seam that keeps a
future shared-memory sibling transport possible (see *Direction*).

Formats are interned per session. The first frame that would cite an unseen `DataFormat` is
preceded by a `type` frame binding it to a session format id (`ft`); enum and bitfield
dictionaries are pushed the same way the first time a format cites them. Nothing is sent twice.
Frames arriving before the peer has started are buffered (up to 64 KiB) rather than processed
outside a session.

Every request carries a `seq`, omitted when zero; `res {seq, value?}` and `err {seq, code, text}`
answer it. Error codes: `unsupported`, `unknown_path`, `unknown_handle`, `access_denied`,
`bad_value`, `not_authoritative`, `too_large`, `unserialisable`, `busy`, `cancelled`, `claimed`.

Under peering, an authority answers a member's `hello` with `claim {seq, cluster, priority, auth?,
key?}`, and the member answers `res` or `err`. What the fields mean and prove is defined in
[PEERING.md](PEERING.md).

## The object mirror

The object mirror synchronises the `BaseObject` world: collections, their objects, properties and
lifecycle. A `sub` pattern of `[=]<type>:<name>` (with `*` globs; `=` means the exact type, no
descendants) arms it, and `unsub` disarms it.

| verb | carries |
| --- | --- |
| `add_name` | a syncable object's name and type, ahead of any reference to it |
| `bind` / `unbind` | a subscription binding a handle to a named object, with its properties |
| `create` / `destroy` | object lifecycle, as the console's `add`/`remove` would |
| `state` | an `online` or `offline` transition; link signals stay local, their state travels as `link-status` |
| `set` / `reset` | a property write, or restore of its initial value |
| `enum_req` / `enum` | a property's enum dictionary, on request |

A `bind` introduces the object it cites, so a client can never bind something it was not told
about. Objects are announced in ascending handle order over the in-order control plane.
Peer-contributed objects are served to peers other than
their contributor, so a hub fans out; the topology this defends is a star, not an arbitrary graph.

## The model plane

The data-model space is one tree. Only nodes with local identity are addressable; structure
without identity is carried by paths alone.

| node class | identity | schema |
| --- | --- | --- |
| device | `CID` | subtree prefix owner |
| element | `EID` | format |
| component | none | path structure only, never handle-bound |

Components are implied by paths: a client reconstructs the tree by splitting
`device:inv.battery.voltage`, and there are no container frames for components. This mirrors the
substrate exactly, since `Component` has no identity to bind while `Device` and `Element` do.

Addresses and patterns share one grammar:

```
address  := ns ':' name ( '.' segment )*
ns       := ident | '=' ident | '*'      ; '=' = exact type, no descendants
name     := ident | glob
segment  := ident | glob
glob     := '*' | '**' | ident-with-'*'
```

`*` matches one segment, `**` zero or more. The object mirror's `[=]<type>:<name>` is this grammar
with zero segments.

### Verbs

- **`model_sub {seq, patterns[], once?, from?, to?, points?}`** is the read surface. It is
  list-valued and every read is a subscription. Reply order is `type` for unseen schema and `add`
  per match not yet bound, then `res {seq}` closes the request. With `once` each match's values
  come before the `res`, behind its `add`; without it they follow the `res`, on the feed.
  Without `once` the patterns stay armed as a live feed: each armed node's feed starts at
  its latest record, or under `from` at the record holding then, and every record after it follows
  on `val`, none coalesced. A live pattern is the creation notification: a node created later that
  matches receives its `add` when it appears. Overlapping patterns arm a node once; a node carries
  one handle and one feed, and an armed node keeps its position, so a `from` reaching a node already
  armed sends nothing earlier. A node serves a bounded number of sessions with live patterns (32, 4
  on small targets); the next one to arm its first pattern is answered `err {code:"busy"}` and
  nothing is armed.
- **`once`** makes the sub a read, answered per match by `val`s carrying the request's `seq`, on
  the control plane, so concurrent reads correlate. Without `from` the read is the latest record, a
  point read; with it, every record from the one holding at `from` through `to` (by default the
  request's arrival), a gap arriving as a null at its start. `points` reduces the window to the
  mean of each of that many equal spans that holds numeric records, stamped with the span's last
  record time.
- **`type`** has two forms, push-only and deduped per session: a format under an `ft` (type,
  count, series kind, unit, rate) and a named dictionary (enum or bitfield members). Formats with
  no wire representation, the same verdict `ows.container_serialisable` gives, are skipped from
  the surface with a log.
- **`add {h, path, class, ft, peer?, tmpl?}`** binds a handle to a path, announces existence and
  cites schema in one frame. It carries no value: values travel on `val` alone. `class`
  is `device` or `element`; `peer` is the hexadecimal owner of a peer-local device and is omitted
  for the global namespace.
- **`tmpl`** is the authority's shape for the path: the component template of every node it
  crosses, the device's own first, each followed by `/` (`Vehicle/Port/EnergyMeter/`). The
  receiver builds components from the path alone, so without it a mirrored device arrives untyped
  and no consumer that discovers by template can see it. A chain that is present is
  authoritative for every node it names: a segment sets that node's template and an empty segment
  clears it, so `Vehicle//EnergyMeter/` unclassifies the middle node and `/` unclassifies a
  device. A chain that is absent says nothing and changes nothing. Terminating each segment is
  what keeps those apart, since a chain is then never the empty string. An introduction omits the
  chain when nothing on the path carries a template, which costs a large unclassified device
  nothing; and a sender that cannot state a chain whole omits it rather than truncate it.
- **`add {path, class:"component", peer?, tmpl}`** refreshes shape. It binds no node and consumes
  no handle; `path` names a component (the bare device path names the device itself) and `tmpl`,
  always present here, covers every node down to it. Existing handles carry values, never shape,
  so a template that changes after a device was introduced - a relay whose own authority
  upgraded, a binding that classifies its tree on a later pass, a template that is cleared -
  reaches downstream sessions only this way. Any reclassification of an existing node, local or
  mirrored, queues the device on every session that advertised `templates`; the introduction pump
  then sends one frame per component under which that session already holds a handle, classified
  or not, under the same control window as every other introduction. The device's own handle
  counts, so a session subscribed to the device alone still learns its root. A session introduced
  to nothing under a component is owed nothing for it, so a fresh mirror refreshes nothing and a
  narrow subscription is refreshed exactly where it looks. A peer without the capability picks the
  shape up from `tmpl` on its next introduction.
- **`val {seq?, h, s:[[t,v],...], lost?}`** is the feed (`seq` names the read or increment it belongs to), deliberately dumb: it is nearly all the bytes on
  a mature link and every field multiplies by sample count. It is lossless: an armed node sends
  every record in order, a held value's changes as much as an event's, and a gap in its history
  arrives once, as a null at the moment the value stopped being known. `lost` reports overrun rather than
  hiding it, the difference between a mirror that is wrong and one that knows where. There is no
  staleness field: staleness is the absence of frames, and `t` plus a disciplined clock lets the
  receiver compute age itself. A null `v` says the value stopped being known at `t`: the mirror
  invalidates rather than stores, and judges it newer-wins like any sample.
- **`model_set {seq, h|path, value}` or `{seq, h|path, reset:true}`** writes an element. The path
  form serves one-shot writers with no binding. `reset` carries no value, because null is a
  legitimate value here, and the receiver never infers the post-reset value: `res {seq, value}`
  carries the authority's applied value, and every other consequence flows back through the feed.

Feeds emit at the end of a commit scope, never per write. Peers ride the per-tick dirty sweep with a
pending set drained each tick; sync holds one pinned cursor per stored element, shared by every
peer, at the lowest position a peer has yet to send.

A feed is a sequence of **increments**. One covers, for every element pending when it opens, the
records from the peer's position to the element's head at that moment, in however many frames that
takes; later records wait for the next. A session has one increment open at a time.

- Its `val`s carry `seq` 2147483647, which no request may use, and `res` with that `seq` closes it.
  The `res` travels in the bundle behind the last `val`; the binary encoding writes it as a `val`
  group with that `seq`, handle 0 and no samples. An increment of a single record or gap is a `val`
  without `seq`, complete by itself.
- The receiver holds the records apart from its elements until the `res`, then applies them in one
  commit scope, so neither a subscriber nor a relayed feed meets part of an increment. A session
  that ends first discards them, and the next session starts from the current state.
- The elements a `model_sub` arms start together: their first values wait until the whole request is
  introduced and its `res` sent, so a mirror never mixes new values with ones from its last session,
  up to the size bound below. The trade is latency: on a slow link the first value waits for the
  request's last `add`. Elements already flowing do not wait, nor does one request for another's
  introductions, so a client that wants early values subscribes in small requests.
- Reads interleave with an increment and apply as they arrive.
- The sender closes an increment once its `val`s reach the remote's `max_frame` (it may overshoot by
  one message) and the rest follow in the next, so a backfill spans several. Elements either side of
  that split are not atomic with each other.
- A receiver whose held records reach three times its own `max_frame` applies them early: a sender
  that ignores the bound loses atomicity, not data.
- A receiver that runs out of memory while holding an increment discards all of it, so its elements
  keep their values from before. One that runs out while applying it still shows every number at its
  new value, though history may lack records; a text or wide value it cannot store reads as unknown,
  never as the old value beside new ones. After a discarded increment or an unknown value it ignores
  the session's further `val`s and restarts the session, which brings the current state, but no
  sooner than 10 seconds after the session began. The value it lost may come back with the same `t` as
  the last one it stored, so it takes that `t` once more; a gap the sender reported still refuses it.

Increments did not raise the protocol version. A receiver that applies each `val` on arrival, whatever
its `seq`, and ignores a `res` it did not ask for ends with the same values, only without the
atomicity. The web client's code does both; any other client must be checked before relying on this.

A `model_set` arriving at a mirror is forwarded to the peer that advertised write access, and the
ack reflects that peer's applied value, not the mirror's optimistic one.

## Console, logs and time

The **console** plane runs a remote session: `cmd {seq, text}` carries a line and needs a nonzero
seq; its output streams back as `console {seq, event:"output", data}` frames under the command's
seq as the command makes it, whatever capabilities the peer advertises, and `result` (the value,
once the output is all sent) or `error` closes it. `suggest {seq, text}` is answered by
`suggestions {seq, complete, suggestions[]}` for remote tab completion. The `console_session`
capability adds the rest of the `console` events (open, input, terminal geometry, close) for a
full interactive terminal over the channel. `/sync console peer=` opens one from the local console.

The **log** plane is a tap: `log_sub` arms it and `log` frames carry lines (`/sync log-sub` from
the console). A peering claim arms log delegation on the authority side so a fleet's logs converge
on its authority, re-armed by each claim rather than by the session so it survives a member
rebooting under a fresh session. Reinjected lines are split-horizon by source so a tap never
echoes.

The **time** plane disciplines clocks. `time_req`/`time_resp` is the pull; `time_push` is a delta
from a node's time authority, and it rides the control plane because a lost delta corrupts every
timestamp the subordinate collects until the next push. The authority is either the peer marked
`time-authority=yes` or, under peering, the member's first claimant.

## Verb index

| capability | verbs |
| --- | --- |
| session | `hello`, `identity`, `res`, `err`, `claim`, `fragment` |
| `objects` | `add_name`, `bind`, `unbind`, `create`, `destroy`, `state`, `set`, `reset`, `enum_req`, `enum`, `sub`, `unsub` |
| `model` | `model_sub`, `type`, `add`, `val`, `model_set` |
| `console` | `cmd`, `result`, `error`, `suggest`, `suggestions` |
| `console_session` | `console` |
| `templates` | `add {class:"component"}` |
| `logs` | `log_sub`, `log` |
| `time` | `time_req`, `time_resp`, `time_push` |

## Sessions over RDP

A `remote=` peer, a UDP server's peers and a dialling member each hold an RDP session
([router/iface/rdp.d](../src/router/iface/rdp.d)): messages up to the session's limit, delivered
whole and in order per lane, repaired by RDP. Control and values share one lane (PCP `ca`), so a
`val` never overtakes the `add` that introduced its handle; logs take a bulk lane (PCP `bk`) of
their own. A producer sends while the session admits bulk, which stops at half its queue, so control
frames always find room above it; the session's room re-invites the producer. A refused control
frame restarts the session, and a refused value or log is backpressure its producer keeps. A session
that closes restarts its peer, and a remote that reboots opens a new session, which a server answers
with a new peer.

## The link contract

`SyncPeer.transport` is any interface delivering raw frames; the encoder calls `transmit_frame` and
never sees the link. A link adapter provides:

1. **Frame delimiting.** One protocol frame per packet. Datagrams get this free; byte streams need
   framing.
2. **Integrity.** Corrupt frames are dropped at the link, never delivered.
3. **Ordered, reliable delivery**, advertised as `reliable` and `ordered` in `InterfaceCaps`. Sync
   supplies none of its own; a link without it is reached through an RDP session (`remote=`).
4. **MTU**: the transport's `actual-mtu`, from which `hello` derives `segment`.
5. **Channels**, where a link carries more than sync: datagram links use distinct ports; point
   streams will use CPC endpoints; RS485 will use an envelope channel byte.

| link | framing | integrity | reliability | status |
| --- | --- | --- | --- | --- |
| UDP unicast (IP or bare MAC) | datagram | UDP checksum | RDP session | built |
| WebSocket | message | TCP | inherent | built |
| shared-memory ring (BL808 M0/D0) | frame per mailbox announcement (`/interface/xram`) | memory | inherent | built |
| UART / RS232 / SPI point link | CPC | CPC CRC | CPC retransmit | designed |
| RS485 multi-drop | Modbus RTU envelope | CRC16 | poll/response | designed |
| UDP multicast feed | datagram | UDP checksum | gap-detect, unicast backfill | designed |

## Direction

Settled design that is not built, tracked in [TODO.md](../TODO.md) under *Sync and peering*:

- **The rest of the read surface.** `meta`/`depth` structure browsing so `sub {patterns:["*:"],
  once, meta, depth:0}` is namespace enumeration; `rate` and `deadband`, with tightest-wins when
  patterns overlap. A coalescing `mode` waits for evidence that the lossless feed costs too much.
- **`move` and `gone`.** Rename or reparent with the handle surviving, because EIDs are
  rename-stable; a device `move` implies a subtree prefix rewrite in O(1). `gone` is terminal, and
  handles are never reused, so there is no ABA hazard.
- **Events and methods.** An event is an element whose series kind is `point`: no retained value,
  no coalescing, replay via `from` through the same store. A method occupies an element index with
  a signature as its schema and is invoked by `call {seq, h|path, args}`; latent commands answer
  late, `cancel` is reserved.
- **Convergence.** The object mirror dissolves into the model plane: `add_name`/`bind`/`unbind`
  become `add`/`sub`/`unsub` on object subtrees, property `set` becomes `set` on projected
  elements, `reset` becomes `set {reset:true}`, `state` a built-in event node on every object,
  `create`/`destroy` a `call` on collection methods, `enum_req` the push-only `type` form.
  Collections become container nodes whose methods mirror the console's auto-generated commands, so
  the CLI and the wire converge on the same signatures. Gated on property projection in
  `manager/id.d`; the mirror stays wire-compatible while `model` comes up beside it.
- **The sibling transport class.** Peers sharing physical memory (BL808 D0/M0) build from one tree,
  so if the id and format tables live in shared memory, EIDs and format ids are common currency
  and introduction is pure overhead. The design keeps it possible with five rules that cost nothing
  now: never bypass the peer's resolve methods, introduction is a peer policy, interning is a peer
  policy, handles are wide enough for raw EIDs (already `ulong`), and nothing downstream requires
  having seen a name.
- **Backpressure as a channel property.** Producers ask for room and suspend; control rides PCP >=
  ca with DEI=0.
  The bulk control walks (registry introduction, model introduction, live re-arm) run as the
  peer's transmit waiter on the transport: the interface invites the peer, the walk asks `tx_ready`
  before every frame and returns whether it wants another invitation, and a bounded transport such
  as the websocket re-invites as its queue drains. Admission is the transport's answer about its own
  queue, framing included, so the producer keeps no byte account that could drift from it. The
  unit of suspension is one frame: a feed or a read parks between frames and resumes at the
  record it stopped on, and template refreshes ride the same feed.
- **The designed transports** in the table above, and `stream=` on `/sync/peer` materialising the
  CPC stack over a byte stream. RS485 is settled: the envelope is a valid Modbus RTU frame with a
  user-space function code so coexistence with foreign slaves is by construction, the master's poll
  is the token, and the adapter lives under the same scheduler as the Modbus master on that port.
  Multicast needs a publisher-owned handle namespace, a third session shape beside foreign and
  sibling: receivers adopt only, gaps are detected by datagram seq and repaired by unicast backfill,
  never by acks on the group.
