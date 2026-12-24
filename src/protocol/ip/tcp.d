module protocol.ip.tcp;

version (ip_stack):
version (UseInternalIPStack):

import urt.array;
import urt.endian;
import urt.hash;
import urt.inet;
import urt.log;
import urt.mem;
import urt.time;
import urt.util : min;

import manager : EventPriority, g_app;
import manager.base : ActiveObject, StateSignal, dyn_cast;
import manager.features : has;

import router.iface;
import router.iface.endpoint;
import router.iface.ethernet;
import router.iface.packet;

import protocol.ip : IPv4Header, IPProtocol, TCPConnection, TCPListener, pseudo_header_checksum_v4;
import protocol.ip.icmp;
import protocol.ip.stack;

static if (has!"inet6")
    import protocol.ip : IPv6Header, pseudo_header_checksum_v6;

//version = DebugTCP;       // buffering / transmission characteristics
//version = DebugTCPProto;  // every segment in/out, state transitions, options

// Outstanding loss-recovery / RTT features. We currently rely on RTO + Fast
// Retransmit only, which is correct but conservative -- the floor is at 1s and
// every RTT sample includes the peer's delay-ACK time. Priority order:
//
//   1. TCP Timestamps (RFC 7323). Per-segment echo of send time gives accurate
//      RTT samples that aren't poisoned by peer delay-ACK, and lets retransmits
//      produce valid samples (sidestepping Karn). Once srtt converges near
//      true RTT, the 1s floor stops mattering. Requires SYN option negotiation
//      and TS echo on every segment we emit.
//
//   2. SACK (RFC 2018). Peer reports received ranges so we retransmit only the
//      gaps instead of everything from snd_una. Big win when multiple segments
//      of a single flight are lost. Needs SACK-permitted in SYN, parser for
//      the option, and gap-aware retransmit/transmit logic.
//
//   3. TLP -- Tail Loss Probe (RFC 8985). For the last segment of a flight
//      (no follow-up to elicit dup-ACKs), send a probe at ~2*srtt to either
//      get an ACK or surface a dup-ACK that triggers Fast Retransmit. Cheap
//      once timestamps are in.

private alias log = Log!"tcp";

nothrow @nogc:


// -------------------------------------------------------------------------
// Constants

enum TcpState : ubyte
{
    closed,
    listen,
    syn_sent,
    syn_received,
    established,
    fin_wait_1,
    fin_wait_2,
    close_wait,
    closing,
    last_ack,
    time_wait,
}

enum TcpFlag : ubyte
{
    fin = 1 << 0,
    syn = 1 << 1,
    rst = 1 << 2,
    psh = 1 << 3,
    ack = 1 << 4,
    urg = 1 << 5,
    ece = 1 << 6,
    cwr = 1 << 7,
}

enum TcpOptionKind : ubyte
{
    end_of_options = 0,
    nop            = 1,
    mss            = 2,
    window_scale   = 3,
    sack_permitted = 4,
    sack           = 5,
    timestamp      = 8,
}

enum size_t TcpDefaultMss     = 536;        // RFC 1122 minimum
enum size_t TcpDefaultMss6    = 1220;       // RFC 9293: the 1280 byte minimum IPv6 MTU less headers
enum size_t TcpEthernetMss    = 1460;       // 1500 - 20 IP - 20 TCP
enum size_t ow_transport_overhead = ow_transport_header_size;
enum size_t TcpSendBufSize    = 8192;
enum size_t TcpRecvBufSize    = 8192;
enum size_t TcpAcceptQueueMax = 16;

enum uint  TcpInitialRtoMs = 1000;
enum uint  TcpMinRtoMs     = 1000;          // RFC 6298 §2.4: floor must clear peer's delay-ACK (RFC 1122 max 500ms) plus actual RTT
enum uint  TcpMaxRtoMs     = 60_000;
enum ubyte TcpMaxRetries   = 5;
enum uint  TcpTimeWaitMs   = 60_000;        // 2 * MSL with MSL=30s
enum uint  TcpFinWait2Ms   = 60_000;        // bound stuck half-closes (Linux default)
enum uint  TcpDelayedAckMs = 200;           // RFC 1122 says <= 500ms; 200 is common
enum uint  TcpClockGranularityMs = 10;      // RFC 6298 G

enum size_t TcpOoOMaxBytes = 4096;
enum size_t TcpOoOMaxSegs  = 8;


// -------------------------------------------------------------------------
// Wire format

struct TcpHeader
{
nothrow @nogc:
align(1):
    ubyte[2] src_port;
    ubyte[2] dst_port;
    ubyte[4] seq;
    ubyte[4] ack;
    ubyte    data_offset_reserved;      // upper 4 bits = data offset (32-bit words)
    ubyte    flags;
    ubyte[2] window;
    ubyte[2] checksum;
    ubyte[2] urgent;

    ubyte data_offset() const pure
        => data_offset_reserved >> 4;
    void  data_offset(ubyte n) pure
    {
        data_offset_reserved = (n & 0x0F) << 4;
    }
}
static assert(TcpHeader.sizeof == 20);


// -------------------------------------------------------------------------
// PCB

// Single out-of-order segment buffered while we wait for the missing prefix.
// `data` is owned (heap-allocated copy of the payload).
struct TcpOooSeg
{
    uint        seq;
    MonoTime    rx_time;
    Array!ubyte data;
}


struct TcpPcb
{
    // Monotonic per-PCB id; lets log lines correlate across a single
    // connection's lifetime amid mixed traffic. Assigned in tcp_assign_id.
    uint id;

    InetAddress local;
    InetAddress remote;

    TcpState state;

    // Send sequence space
    uint snd_iss;       // initial send seq
    uint snd_una;       // oldest unacked seq
    uint snd_nxt;       // next seq to send
    uint snd_wnd;       // peer's advertised window

    // Receive sequence space
    uint rcv_irs;       // peer's initial seq
    uint rcv_nxt;       // next expected seq
    uint rcv_wnd;       // our advertised window

    ushort send_mss;    // MSS we'll use when sending (peer's MSS or default)

    // Cached route. Refreshed when route_generation() ticks; lets transmit
    // skip per-segment route lookup and lets MSS track the egress MTU.
    BaseInterface route_egress;
    union
    {
        IPAddr route_next_hop;
        static if (has!"inet6")
            IPv6Addr route_next_hop6;
    }
    uint     route_gen;
    bool     local_delivery;    // dst is one of our IPs; bypass egress, deliver up

    // Send/recv buffers (linear; recv_buf[0] is at sequence rcv_irs+1 + read_offset
    // — we slide both via Array.remove on consume)
    Array!ubyte send_buf;
    Array!ubyte recv_buf;
    MonoTime recv_time;

    // Flags
    bool fin_sent;          // we've sent FIN (snd_nxt includes its sequence)
    bool fin_seen;          // peer sent FIN
    bool fin_pending;       // app closed; FIN to be sent once send_buf drains

    // Retransmit timing
    MonoTime last_send;
    uint     rto_ms;
    ubyte    retries;

    // Fast Retransmit (RFC 5681 §3.2). Counts duplicate ACKs since last
    // forward progress; on the third we retransmit snd_una immediately
    // instead of waiting for RTO. fast_rxmit_done suppresses repeat firing
    // within a single loss event -- cleared once snd_una advances again.
    // last_ack_wnd is the wnd field of the previous ACK we accepted; an ACK
    // only counts as a dup if its window matches (RFC 5681 criterion (e)),
    // otherwise window-update ACKs would falsely trip fast retransmit.
    ubyte    dup_ack_count;
    bool     fast_rxmit_done;
    uint     last_ack_wnd;

    // RTT estimation (RFC 6298). srtt_ms == 0 means no measurement yet.
    uint     srtt_ms;
    uint     rttvar_ms;
    MonoTime rtt_send_time;     // .ticks == 0 = no sample in flight (Karn)
    uint     rtt_send_seq;      // sample completes when ack >= this

    // Delayed ACK (RFC 1122 4.2.3.2)
    bool     ack_pending;
    MonoTime ack_deadline;

    // Out-of-order segments held while we wait for the missing prefix.
    Array!TcpOooSeg ooo_buf;
    uint     ooo_total_bytes;

    // Time-wait
    MonoTime time_wait_start;

    // FIN_WAIT_2 timeout
    MonoTime fin_wait_2_start;

    // Zero-window probe (RFC 1122 4.2.2.17). Armed when peer's window is 0
    // and we have data queued; disarmed once the window reopens or the probe
    // creates unacked data (retransmit timer takes over from there).
    MonoTime persist_deadline;          // .ticks == 0 = not armed
    uint     persist_rto_ms;

    // Listen-state state:
    Array!(TcpPcb*) accept_queue;       // completed conns awaiting accept
    Array!(TcpPcb*) child_list;         // all children (synrcvd + accept queue) for cleanup

    // Set on child PCBs to reference the listener that spawned them.
    TcpPcb* parent;

    // Owner socket handle (set by socket layer).
    int handle;

    bool is_listener;

    // Pending notifications consumed by the socket layer.
    bool readable_event;
    bool writable_event;
    bool accept_event;
    bool error_event;

    version (UseInternalIPStack) union
    {
        TCPConnection* conn_owner;
        TCPListener*   listen_owner;
    }
}


// -------------------------------------------------------------------------
// PCB registry

__gshared Array!(TcpPcb*) _pcbs;
__gshared uint _pcb_next_id = 1;


void tcp_assign_id(TcpPcb* pcb)
{
    if (pcb.id == 0)
        pcb.id = _pcb_next_id++;
}

void tcp_register(TcpPcb* pcb)
{
    tcp_assign_id(pcb);
    foreach (p; _pcbs[])
        if (p is pcb)
            return;
    _pcbs ~= pcb;
}

void tcp_unregister(TcpPcb* pcb)
{
    foreach (i, p; _pcbs[])
    {
        if (p is pcb)
        {
            _pcbs.remove(i);
            return;
        }
    }
}


// -------------------------------------------------------------------------
// Cached-egress lifetime
//
// PCBs cache a BaseInterface pointer for the fast send path. We subscribe
// once per distinct interface and refcount how many PCBs reference it; on
// the interface's offline signal we sweep all PCBs that pointed at it and
// clear their cache. All mutation of pcb.route_egress must go through
// set_pcb_egress so the bookkeeping stays consistent.

private struct IfaceRef
{
    BaseInterface iface;
    uint count;
}

private struct IfaceWatcher
{
nothrow @nogc:

    void track(BaseInterface iface)
    {
        if (!iface)
            return;
        foreach (ref r; _refs[])
            if (r.iface is iface)
            {
                ++r.count;
                return;
            }
        _refs ~= IfaceRef(iface, 1);
        iface.subscribe(&on_state);
    }

    void untrack(BaseInterface iface)
    {
        if (!iface)
            return;
        foreach (i, ref r; _refs[])
            if (r.iface is iface)
            {
                if (--r.count == 0)
                {
                    iface.unsubscribe(&on_state);
                    _refs.remove(i);
                }
                return;
            }
    }

    void on_state(ActiveObject obj, StateSignal sig)
    {
        if (sig != StateSignal.offline && sig != StateSignal.link_down)
            return;
        auto iface = dyn_cast!BaseInterface(obj);
        foreach (pcb; _pcbs[])
            if (pcb.route_egress is iface)
                set_pcb_egress(pcb, null);
    }

private:
    Array!IfaceRef _refs;
}

__gshared IfaceWatcher _iface_watcher;


void set_pcb_egress(TcpPcb* pcb, BaseInterface new_iface)
{
    if (pcb.route_egress is new_iface)
        return;
    _iface_watcher.untrack(pcb.route_egress);
    pcb.route_egress = new_iface;
    _iface_watcher.track(new_iface);
}


private struct HeldSegment
{
    HeldSegment* next;
    InetAddress src;
    InetAddress dst;
    MonoTime rx_time;
    size_t length;      // the segment follows
}

// a segment to one of our own addresses arrives inside the send that emitted it, before the sender's state has advanced
private struct HeldSegments
{
nothrow @nogc:

    bool sending;

    void hold(ref IPStack stack, ref const InetAddress src, ref const InetAddress dst, const(ubyte)[] segment, MonoTime rx_time)
    {
        void[] memory = alloc(HeldSegment.sizeof + segment.length);
        if (!memory)
            return;
        auto s = cast(HeldSegment*)memory.ptr;
        s.next = null;
        s.src = src;
        s.dst = dst;
        s.rx_time = rx_time;
        s.length = segment.length;
        (cast(ubyte*)(s + 1))[0 .. segment.length] = segment[];
        *(_last ? &_last.next : &_first) = s;
        _last = s;
        _stack = &stack;
        if (!_scheduled && g_app)
            _scheduled = g_app.post_event(&wake, getTime(), EventPriority.control);
    }

    void deliver()
    {
        HeldSegment* s = _first;
        _first = _last = null;
        while (s)
        {
            tcp_segment_input(*_stack, s.src, s.dst, (cast(ubyte*)(s + 1))[0 .. s.length], s.rx_time, true);
            HeldSegment* next = s.next;
            free((cast(void*)s)[0 .. HeldSegment.sizeof + s.length]);
            s = next;
        }
    }

private:
    HeldSegment* _first, _last;
    IPStack* _stack;
    bool _scheduled;

    void wake(MonoTime)
    {
        _scheduled = false;
        deliver();
    }
}

__gshared HeldSegments _held;


// -------------------------------------------------------------------------
// Public API

void tcp_listen(TcpPcb* pcb)
{
    pcb.state        = TcpState.listen;
    pcb.is_listener  = true;
    pcb.rcv_wnd      = TcpRecvBufSize;
    tcp_register(pcb);
    version (DebugTCP)
        log.trace("c", pcb.id, " listen :", pcb.local.port);
}

bool tcp_connect(ref IPStack stack, TcpPcb* pcb)
{
    if (pcb.local.port == 0 || pcb.remote.port == 0)
        return false;
    refresh_route(stack, pcb);
    // ether needs no egress up front: an unbound connect floods its SYN and the reply pins it
    if (!pcb.route_egress && !pcb.local_delivery && pcb.remote.family != AddressFamily.ether)
        return false;
    if (pcb.local.family == AddressFamily.ipv4 && pcb.local.addr_any)
    {
        IPAddr src = stack.select_source_v4(pcb.remote._a.ipv4.addr);
        if (src == IPAddr.any)
            return false;
        pcb.local = InetAddress(src, pcb.local.port);
    }
    static if (has!"inet6")
    {
        if (pcb.remote.family == AddressFamily.ipv6)
        {
            IPv6Addr remote = pcb.remote._a.ipv6.addr;
            if (remote.is_multicast)
                return false;
            if (pcb.local.addr_any)
            {
                uint zone = pcb.remote._a.ipv6.scope_id;
                IPv6Addr src = stack.select_source_v6(remote, interface_for_scope(zone));
                if (src == IPv6Addr.any)
                    return false;
                if (pcb.route_egress)
                    zone = pcb.route_egress.scope_id;
                pcb.local = InetAddress(src, pcb.local.port, 0, src.is_link_local ? zone : 0);
            }
        }
    }

    pcb.snd_iss   = generate_iss();
    pcb.snd_una   = pcb.snd_iss;
    pcb.snd_nxt   = pcb.snd_iss + 1;        // SYN consumes one sequence
    pcb.rcv_wnd   = TcpRecvBufSize;
    pcb.rto_ms    = TcpInitialRtoMs;
    pcb.state     = TcpState.syn_sent;
    tcp_register(pcb);      // findable before SYN goes out, in case of synchronous loopback delivery

    log.info("c", pcb.id, " connect ", pcb.local, " -> ", pcb.remote, " egress=", pcb.route_egress ? pcb.route_egress.name[] : "<null>");

    send_segment_at(stack, pcb, TcpFlag.syn, pcb.snd_iss, null);
    start_rtt_sample(pcb, pcb.snd_nxt);
    pcb.last_send = getTime();
    return true;
}

void tcp_close(ref IPStack stack, TcpPcb* pcb)
{
    log.info("c", pcb.id, " tcp_close called in state=", pcb.state, " (", pcb.local.port, "->:", pcb.remote.port, ")");

    final switch (pcb.state) with (TcpState)
    {
        case closed:
            return;
        case listen:
            // RST any unaccepted children. Accepted children have already been
            // removed from child_list by tcp_accept and are independent.
            foreach (c; pcb.child_list[])
            {
                c.parent = null;        // detach so free_pcb doesn't try to remove
                if (c.state != closed)
                    send_segment_at(stack, c, TcpFlag.rst, c.snd_nxt, null);
                c.state = closed;
                tcp_unregister(c);
                free_pcb(c);
            }
            pcb.child_list.clear();
            pcb.accept_queue.clear();
            pcb.state = closed;
            tcp_unregister(pcb);
            return;
        case syn_sent:
            pcb.state = closed;
            tcp_unregister(pcb);
            return;
        case syn_received:
        case established:
        case close_wait:
            // Defer FIN until queued data has drained from send_buf;
            // transmit_pending will emit it and transition state.
            pcb.fin_pending = true;
            transmit_pending(stack, pcb);
            return;
        case fin_wait_1:
        case fin_wait_2:
        case closing:
        case last_ack:
        case time_wait:
            return;     // already winding down
    }
}

size_t tcp_send_data(ref IPStack stack, TcpPcb* pcb, const(ubyte)[] data)
{
    if (pcb.state != TcpState.established && pcb.state != TcpState.close_wait)
        return 0;

    size_t free = TcpSendBufSize - pcb.send_buf.length;
    size_t n = data.length < free ? data.length : free;

    version (DebugTCP)
    {
        if (n < data.length)
            log.trace("c", pcb.id, " send req=", data.length, " accepted=", n, " buf=", pcb.send_buf.length + n, '/', TcpSendBufSize, " (full)");
        else if (data.length > 0)
            log.trace("c", pcb.id, " send req=", data.length, " accepted=", n, " buf=", pcb.send_buf.length + n, '/', TcpSendBufSize);
    }

    if (n == 0)
        return 0;

    pcb.send_buf ~= data[0 .. n];
    transmit_pending(stack, pcb);
    return n;
}

size_t tcp_recv_data(TcpPcb* pcb, ubyte[] buf)
{
    size_t avail = pcb.recv_buf.length;
    size_t n = buf.length < avail ? buf.length : avail;
    if (n == 0)
        return 0;

    buf[0 .. n] = pcb.recv_buf[0 .. n];
    pcb.recv_buf.remove(0, n);
    pcb.rcv_wnd = cast(uint)(TcpRecvBufSize - pcb.recv_buf.length);
    return n;
}

void tcp_consume_data(ref IPStack stack, TcpPcb* pcb, size_t bytes)
{
    if (bytes > pcb.recv_buf.length)
        bytes = pcb.recv_buf.length;
    if (bytes == 0)
        return;

    uint old_window = pcb.rcv_wnd;
    pcb.recv_buf.remove(0, bytes);
    pcb.rcv_wnd = cast(uint)(TcpRecvBufSize - pcb.recv_buf.length);
    pcb.readable_event = pcb.recv_buf.length != 0;
    if (pcb.recv_buf.length == 0)
        pcb.recv_time = MonoTime.init;

    // receiver-side SWS avoidance: only advertise growth when the peer may be stalled on the
    // old window or a full segment's worth opened up; other traffic carries the current window
    uint threshold = pcb.send_mss < TcpRecvBufSize / 2 ? pcb.send_mss : TcpRecvBufSize / 2;
    if (pcb.rcv_wnd > old_window && (old_window < threshold || pcb.rcv_wnd - old_window >= threshold) &&
        (pcb.state == TcpState.established || pcb.state == TcpState.fin_wait_1 ||
         pcb.state == TcpState.fin_wait_2 || pcb.state == TcpState.close_wait))
    {
        send_segment_at(stack, pcb, TcpFlag.ack, pcb.snd_nxt, null);
        pcb.ack_pending = false;
    }
}

bool tcp_accept(TcpPcb* listener, out TcpPcb* accepted)
{
    if (!listener.is_listener || listener.accept_queue.length == 0)
        return false;
    accepted = listener.accept_queue[0];
    listener.accept_queue.remove(0);
    // Accepted child is now independent: remove from parent's child_list,
    // null parent ref so its later cleanup doesn't try to remove from us.
    foreach (i, c; listener.child_list[])
    {
        if (c is accepted)
        {
            listener.child_list.remove(i);
            break;
        }
    }
    accepted.parent = null;
    return true;
}

void tcp_shutdown_write(ref IPStack stack, TcpPcb* pcb)
{
    if (pcb.state == TcpState.established || pcb.state == TcpState.close_wait)
    {
        pcb.fin_pending = true;
        transmit_pending(stack, pcb);
    }
}


private void tcp_app_deliver(TcpPcb* pcb, const(ubyte)[] bytes, MonoTime rx_time)
{
    if (pcb.recv_buf.length == 0)
        pcb.recv_time = rx_time;
    pcb.recv_buf ~= bytes;
    pcb.readable_event = true;
    version (UseInternalIPStack)
        if (pcb.conn_owner !is null)
            pcb.conn_owner.queue_service();
}


// -------------------------------------------------------------------------
// Ingress

void tcp_input(ref IPStack stack, const(Packet)* pkt)
{
    if (pkt.data.length < IPv4Header.sizeof + TcpHeader.sizeof)
        return;
    const ip = cast(const IPv4Header*)pkt.data.ptr;
    size_t ip_hdr_len = ip.ihl * 4;
    if (pkt.data.length < ip_hdr_len + TcpHeader.sizeof)
        return;

    // Trim to IP total_length: Ethernet pads small frames to 46-byte minimum
    // payload, and pkt.data may include those padding bytes.
    size_t ip_total = ip.total_length.bigEndianToNative!ushort;
    if (ip_total < ip_hdr_len + TcpHeader.sizeof || ip_total > pkt.data.length)
        return;

    const(ubyte)[] tcp_seg = (cast(const(ubyte)*)pkt.data.ptr)[ip_hdr_len .. ip_total];
    tcp_segment_input(stack, InetAddress(IPAddr(ip.src), 0), InetAddress(IPAddr(ip.dst), 0), tcp_seg, pkt.creation_time, pkt.checksum_pending || pkt.checksum_verified);
}

static if (has!"inet6")
void tcp_input6(ref IPStack stack, const(Packet)* pkt, size_t l4_offset, BaseInterface iface)
{
    const ip = cast(const IPv6Header*)pkt.data.ptr;
    IPv6Addr src = ip.src_addr, dst = ip.dst_addr;
    if (dst.is_multicast)
        return;

    const(ubyte)[] segment = (cast(const(ubyte)[])pkt.data)[l4_offset .. $];
    if (!pkt.checksum_pending && !pkt.checksum_verified &&
        internet_checksum(segment, pseudo_header_checksum_v6(ip.src, ip.dst, cast(uint)segment.length, IPProtocol.tcp)) != 0)
        return;

    uint zone = iface ? iface.scope_id : 0;
    tcp_segment_input(stack, InetAddress(src, 0, 0, src.is_link_local ? zone : 0), InetAddress(dst, 0, 0, dst.is_link_local ? zone : 0), segment, pkt.creation_time, true);
}

// src/dst ports arrive zero here; they are filled in from the TCP header
void tcp_segment_input(ref IPStack stack, ref InetAddress src, ref InetAddress dst, const(ubyte)[] tcp_seg, MonoTime rx_time, bool checksum_trusted = false)
{
    if (tcp_seg.length < TcpHeader.sizeof)
        return;
    const t = cast(const TcpHeader*)tcp_seg.ptr;

    size_t tcp_hdr_len = t.data_offset * 4;
    if (tcp_hdr_len < TcpHeader.sizeof || tcp_hdr_len > tcp_seg.length)
        return;

    if (!checksum_trusted && internet_checksum(tcp_seg, transport_pseudo_checksum(src, dst, IPProtocol.tcp, cast(ushort)tcp_seg.length)) != 0)
        return;

    if (_held.sending)
        return _held.hold(stack, src, dst, tcp_seg, rx_time);

    src.port = t.src_port.bigEndianToNative!ushort;
    dst.port = t.dst_port.bigEndianToNative!ushort;
    uint   seq   = t.seq.bigEndianToNative!uint;
    uint   ack   = t.ack.bigEndianToNative!uint;
    uint   wnd   = t.window.bigEndianToNative!ushort;
    ubyte  flags = t.flags;
    const(ubyte)[] payload = tcp_seg[tcp_hdr_len .. $];

    TcpPcb* pcb = find_pcb_4tuple(dst, src);
    if (!pcb)
        pcb = find_listener(dst);

    if (!pcb)
    {
        if (!(flags & TcpFlag.rst))
            send_rst_for_unknown(stack, src, dst, seq, ack, flags, payload.length);
        return;
    }

    // an unbound local pins to the address the peer reached us at; for ether that also picks the egress
    if (!pcb.is_listener && pcb.local.addr_any)
        pcb.local = dst;

    process_segment(stack, pcb, src, dst, t, seq, ack, wnd, flags, payload, rx_time);
}


// -------------------------------------------------------------------------
// Tick (retransmit + time-wait expiry)

void tcp_tick(ref IPStack stack, MonoTime now)
{
    _held.deliver();

    Array!(TcpPcb*) doomed;

    foreach (pcb; _pcbs[])
    {
        // Time-wait expiry
        if (pcb.state == TcpState.time_wait)
        {
            if (now - pcb.time_wait_start >= TcpTimeWaitMs.msecs)
            {
                pcb.state = TcpState.closed;
                doomed ~= pcb;
            }
            continue;
        }

        // FIN_WAIT_2 timeout: peer never sent FIN. Bound the leak.
        if (pcb.state == TcpState.fin_wait_2)
        {
            if (now - pcb.fin_wait_2_start >= TcpFinWait2Ms.msecs)
            {
                log.warning("c", pcb.id, " fin_wait_2 timeout (peer never closed)");
                pcb.state = TcpState.closed;
                doomed ~= pcb;
                continue;
            }
        }

        // Delayed ACK flush
        if (pcb.ack_pending && now >= pcb.ack_deadline)
            send_segment_at(stack, pcb, TcpFlag.ack, pcb.snd_nxt, null);

        // Zero-window probe: send 1 byte (or FIN) of new data; the peer's
        // response carries the current window, breaking the deadlock if the
        // peer's window-update was lost. Once snd_nxt advances, the regular
        // retransmit timer drives further probes with backoff.
        if (pcb.persist_deadline.ticks != 0 && now >= pcb.persist_deadline)
        {
            uint sent_offset = pcb.snd_nxt - pcb.snd_una;
            if (sent_offset < pcb.send_buf.length)
            {
                // Defensive: prior crash here (AV reading data slice) suggested
                // either send_buf.ptr was null with non-zero length, or pcb itself
                // was freed. Validate before slicing so we capture state instead
                // of crashing if it recurs.
                auto buf = pcb.send_buf[];
                if (buf.ptr is null || sent_offset + 1 > buf.length)
                {
                    log.error("c", pcb.id, " persist-probe: send_buf inconsistent (state=", pcb.state,
                              " snd_una=", pcb.snd_una, " snd_nxt=", pcb.snd_nxt,
                              " sent_offset=", sent_offset, " buf.length=", buf.length,
                              " buf.ptr=", cast(size_t)buf.ptr, ") -- skipping probe");
                    pcb.persist_deadline = MonoTime.init;
                    continue;
                }
                const(ubyte)[] probe = buf[sent_offset .. sent_offset + 1];
                send_segment_at(stack, pcb, TcpFlag.psh, pcb.snd_nxt, probe);
                pcb.snd_nxt += 1;
                pcb.last_send = now;
                version (DebugTCP)
                    log.trace("c", pcb.id, " zero-window probe seq=", pcb.snd_nxt - 1);
            }
            else if (pcb.fin_pending && !pcb.fin_sent)
            {
                send_segment_at(stack, pcb, TcpFlag.fin | TcpFlag.ack, pcb.snd_nxt, null);
                pcb.snd_nxt += 1;
                pcb.fin_sent = true;
                pcb.state = (pcb.state == TcpState.close_wait) ? TcpState.last_ack : TcpState.fin_wait_1;
                pcb.last_send = now;
                version (DebugTCP)
                    log.trace("c", pcb.id, " zero-window probe FIN");
            }
            pcb.persist_deadline = MonoTime.init;       // retransmit timer takes over
        }

        // Retransmit unacked data / control
        bool has_unacked = false;
        switch (pcb.state) with (TcpState)
        {
            case syn_sent:
            case syn_received:
                has_unacked = true;
                break;
            case established:
            case fin_wait_1:
            case fin_wait_2:
            case close_wait:
            case closing:
            case last_ack:
                has_unacked = (pcb.snd_una != pcb.snd_nxt);
                break;
            default:
                break;
        }
        if (!has_unacked)
            continue;

        if (now - pcb.last_send < pcb.rto_ms.msecs)
            continue;

        if (pcb.retries >= TcpMaxRetries)
        {
            log.warning("c", pcb.id, " abort: max retries exhausted in state=", pcb.state, " (peer unreachable?)");
            pcb.error_event = true;
            pcb.state = TcpState.closed;
            doomed ~= pcb;
            continue;
        }
        ++pcb.retries;
        pcb.rto_ms = pcb.rto_ms * 2;
        if (pcb.rto_ms > TcpMaxRtoMs)
            pcb.rto_ms = TcpMaxRtoMs;

        retransmit(stack, pcb);
        log_recovery_features_needed(pcb, /*was_rto:*/true);
        pcb.last_send = now;
    }

    foreach (pcb; doomed[])
    {
        tcp_unregister(pcb);
        // The socket layer owns the PCB allocation; it'll free it after observing
        // the error/closed state. If there's no socket attached (handle == 0),
        // free here.
        if (pcb.handle == 0)
            free_pcb(pcb);
    }
}


// -------------------------------------------------------------------------
// PMTU Discovery: drop our send_mss when an upstream router signals that our
// segment couldn't fit. RFC 1191, RFC 8201. A legacy IPv4 router supplies no
// next-hop MTU (0) -- step down to a conservative floor.

void tcp_packet_too_big(ref IPStack stack, ref const InetAddress local, ref const InetAddress remote, uint next_hop_mtu)
{
    TcpPcb* pcb = find_pcb_4tuple(local, remote);
    if (!pcb)
        return;

    uint floor = local.family == AddressFamily.ipv6 ? cast(uint)TcpDefaultMss6 : cast(uint)TcpDefaultMss;
    uint headers = tcp_ip_headers(local.family);
    if (next_hop_mtu < headers + floor)
        next_hop_mtu = headers + floor;
    if (next_hop_mtu - headers >= pcb.send_mss)
        return;             // ICMP suggests the same or larger MSS; ignore

    version (DebugTCP)
        log.info("c", pcb.id, " PMTU mss ", pcb.send_mss, " -> ", next_hop_mtu - headers, " (next-hop MTU=", next_hop_mtu, ")");

    pcb.send_mss = cast(ushort)(next_hop_mtu - headers);

    if (pcb.state < TcpState.established || pcb.snd_una == pcb.snd_nxt)
        return;

    // everything in flight at the old size was lost, so all of it goes again
    invalidate_rtt_sample(pcb);
    resend(stack, pcb, true);
    pcb.last_send = getTime();
}


// -------------------------------------------------------------------------
// State machine

private:

void process_segment(ref IPStack stack, TcpPcb* pcb, ref const InetAddress src, ref const InetAddress dst, const TcpHeader* t,
                     uint seq, uint ack, uint wnd, ubyte flags, const(ubyte)[] payload, MonoTime rx_time)
{
    version (DebugTCPProto)
        log.trace("c", pcb.id, " << ", flags_str(flags), " seq=", seq, " ack=", ack, " len=", payload.length, " wnd=", wnd, " state=", pcb.state);

    // RFC 793 §3.9 ordered processing.

    // ---------- LISTEN ----------
    if (pcb.state == TcpState.listen)
    {
        if (flags & TcpFlag.rst)
            return;
        if (flags & TcpFlag.ack)
        {
            send_rst_for_unknown(stack, src, dst, seq, ack, flags, payload.length);
            return;
        }
        if (flags & TcpFlag.syn)
            spawn_child_from_listen(stack, pcb, src, dst, t, seq, wnd);
        return;
    }

    // ---------- SYN_SENT ----------
    if (pcb.state == TcpState.syn_sent)
    {
        bool acceptable_ack = false;
        if (flags & TcpFlag.ack)
        {
            if (seq_le(ack, pcb.snd_iss) || seq_gt(ack, pcb.snd_nxt))
            {
                if (!(flags & TcpFlag.rst))
                    send_segment_raw(stack, pcb.local, pcb.remote, ack, 0, TcpFlag.rst, 0, null);
                return;
            }
            acceptable_ack = true;
        }
        if (flags & TcpFlag.rst)
        {
            if (acceptable_ack)
            {
                log.warning("c", pcb.id, " RST during connect (refused) ", pcb.remote);
                pcb.state = TcpState.closed;
                pcb.error_event = true;
                tcp_unregister(pcb);
            }
            return;
        }
        if (flags & TcpFlag.syn)
        {
            pcb.rcv_irs = seq;
            pcb.rcv_nxt = seq + 1;
            if (acceptable_ack)
                pcb.snd_una = ack;
            pcb.snd_wnd = wnd;
            parse_options(t, pcb);

            if (seq_gt(pcb.snd_una, pcb.snd_iss))
            {
                pcb.state = TcpState.established;
                finish_rtt_sample(pcb, ack, getTime());     // SYN-ACK round-trip
                version (DebugTCP)
                    log.trace("c", pcb.id, " established (active) mss=", pcb.send_mss, " peer_wnd=", pcb.snd_wnd);
                send_segment_at(stack, pcb, TcpFlag.ack, pcb.snd_nxt, null);
                pcb.writable_event = true;
                pcb.retries = 0;
            }
            else
            {
                // Simultaneous open
                pcb.state = TcpState.syn_received;
                send_segment_at(stack, pcb, TcpFlag.syn | TcpFlag.ack, pcb.snd_iss, null);
            }
        }
        return;
    }

    // ---------- Synchronized states ----------

    // 1. Sequence number check
    if (!check_in_window(pcb, seq, payload.length, flags))
    {
        if (!(flags & TcpFlag.rst))
            send_segment_at(stack, pcb, TcpFlag.ack, pcb.snd_nxt, null);
        return;
    }

    // 2. RST
    if (flags & TcpFlag.rst)
    {
        if (pcb.state == TcpState.syn_received && pcb.parent)
        {
            // Refused passive open
            log.warning("c", pcb.id, " RST during passive open from ", pcb.remote);
            remove_child(pcb.parent, pcb);
            pcb.state = TcpState.closed;
            tcp_unregister(pcb);
            free_pcb(pcb);
        }
        else
        {
            log.warning("c", pcb.id, " RST in state=", pcb.state, " from ", pcb.remote);
            pcb.state = TcpState.closed;
            pcb.error_event = true;
            tcp_unregister(pcb);
        }
        return;
    }

    // 3. SYN in synchronized state -> connection has been broken
    if (flags & TcpFlag.syn)
    {
        log.warning("c", pcb.id, " SYN in synchronized state=", pcb.state, " (peer crashed?); aborting");
        send_segment_at(stack, pcb, TcpFlag.rst, pcb.snd_nxt, null);
        pcb.state = TcpState.closed;
        pcb.error_event = true;
        tcp_unregister(pcb);
        return;
    }

    // 4. ACK
    if (!(flags & TcpFlag.ack))
        return;

    if (pcb.state == TcpState.syn_received)
    {
        if (seq_le(pcb.snd_una, ack) && seq_le(ack, pcb.snd_nxt))
        {
            pcb.snd_una = ack;
            pcb.snd_wnd = wnd;
            pcb.state = TcpState.established;
            finish_rtt_sample(pcb, ack, getTime());     // SYN-ACK round-trip
            version (DebugTCP)
                log.trace("c", pcb.id, " established (passive) mss=", pcb.send_mss, " peer_wnd=", pcb.snd_wnd);
            pcb.retries = 0;

            if (pcb.parent)
            {
                TcpPcb* parent = pcb.parent;
                bool taken = false;
                version (UseInternalIPStack)
                {
                    if (parent.listen_owner !is null)
                    {
                        // Endpoint layer takes the child directly; it becomes independent.
                        remove_child(parent, pcb);
                        pcb.parent = null;
                        parent.listen_owner.on_child(pcb, rx_time);
                        taken = true;
                    }
                }
                if (!taken)
                {
                    if (parent.accept_queue.length < TcpAcceptQueueMax)
                    {
                        parent.accept_queue ~= pcb;
                        parent.accept_event = true;
                    }
                    else
                    {
                        send_segment_at(stack, pcb, TcpFlag.rst, pcb.snd_nxt, null);
                        remove_child(parent, pcb);
                        pcb.state = TcpState.closed;
                        tcp_unregister(pcb);
                        free_pcb(pcb);
                        return;
                    }
                }
            }
        }
        else
        {
            send_segment_at(stack, pcb, TcpFlag.rst, ack, null);
            return;
        }
    }

    if (pcb.state == TcpState.established ||
        pcb.state == TcpState.fin_wait_1 ||
        pcb.state == TcpState.fin_wait_2 ||
        pcb.state == TcpState.close_wait ||
        pcb.state == TcpState.closing  ||
        pcb.state == TcpState.last_ack)
    {
        if (seq_lt(ack, pcb.snd_una))
        {
            // Stale duplicate ACK - ignore
        }
        else if (seq_gt(ack, pcb.snd_nxt))
        {
            send_segment_at(stack, pcb, TcpFlag.ack, pcb.snd_nxt, null);
            return;
        }
        else if (seq_lt(pcb.snd_una, ack) || ack == pcb.snd_una)
        {
            uint acked_total = ack - pcb.snd_una;
            pcb.snd_una = ack;
            pcb.snd_wnd = wnd;
            // RFC 6298 §5.3: ACK of new data restarts the RTO timer from now.
            // Without this, last_send stays anchored on the oldest in-flight
            // segment and a slow-but-steady receiver triggers spurious retransmits.
            if (acked_total > 0)
            {
                pcb.retries = 0;
                pcb.last_send = getTime();
                pcb.dup_ack_count = 0;
                pcb.fast_rxmit_done = false;
            }
            else if (payload.length == 0 && !(flags & (TcpFlag.syn | TcpFlag.fin)) &&
                     pcb.snd_una != pcb.snd_nxt && wnd == pcb.last_ack_wnd)
            {
                // RFC 5681 §3.2 strict duplicate ACK: outstanding data, ACK is
                // pure, ack number unchanged, AND window unchanged (window-update
                // ACKs without new data must not count -- they don't indicate
                // a peer-side gap). Three of these mean a segment is missing in
                // the peer's stream; retransmit snd_una immediately rather than
                // waiting for RTO.
                if (++pcb.dup_ack_count == 3 && !pcb.fast_rxmit_done)
                {
                    pcb.fast_rxmit_done = true;
                    log.info("c", pcb.id, " fast retransmit (3 dup-ACK) snd_una=", pcb.snd_una, " snd_nxt=", pcb.snd_nxt);
                    retransmit(stack, pcb);     // also invalidates RTT sample (Karn)
                    log_recovery_features_needed(pcb, /*was_rto:*/false);
                    pcb.last_send = getTime();
                }
            }
            pcb.last_ack_wnd = wnd;
            // finish_rtt_sample updates rto_ms when a sample is in flight.
            // If invalidated (Karn), rto_ms stays at the doubled value until
            // a future sample completes cleanly.
            finish_rtt_sample(pcb, ack, getTime());

            // FIN-was-sent and FIN-is-acked accounting:
            // If fin_sent, the last sequence (snd_nxt - 1) is the FIN's sequence (no byte in send_buf).
            // The number of *data* bytes acked = acked_total - (1 if FIN now acked else 0).
            uint data_acked = acked_total;
            if (pcb.fin_sent && ack == pcb.snd_nxt && data_acked > 0)
                data_acked -= 1;

            if (data_acked > pcb.send_buf.length)
                data_acked = cast(uint)pcb.send_buf.length;
            if (data_acked > 0)
            {
                pcb.send_buf.remove(0, data_acked);
                version (DebugTCP)
                    log.trace("c", pcb.id, " ack +", data_acked, "B buf=", pcb.send_buf.length, '/', TcpSendBufSize, " peer_wnd=", wnd);
            }

            pcb.writable_event = true;

            // FIN-acked state transitions
            if (pcb.fin_sent && ack == pcb.snd_nxt)
            {
                if (pcb.state == TcpState.fin_wait_1)
                {
                    pcb.state = TcpState.fin_wait_2;
                    pcb.fin_wait_2_start = getTime();
                }
                else if (pcb.state == TcpState.closing)
                {
                    pcb.state = TcpState.time_wait;
                    pcb.time_wait_start = getTime();
                }
                else if (pcb.state == TcpState.last_ack)
                {
                    pcb.state = TcpState.closed;
                    version (DebugTCP)
                        log.trace("c", pcb.id, " closed (graceful)");
                    tcp_unregister(pcb);
                    if (pcb.handle == 0)
                        free_pcb(pcb);
                    return;
                }
            }
        }
    }

    if (pcb.state == TcpState.time_wait)
    {
        // ACK any retransmissions, restart 2MSL. A bare ACK gets no answer, or two ends in TIME_WAIT never stop.
        if (payload.length || (flags & TcpFlag.fin))
        {
            send_segment_at(stack, pcb, TcpFlag.ack, pcb.snd_nxt, null);
            pcb.time_wait_start = getTime();
        }
        return;
    }

    // 6. Process payload data (only in states that accept data)
    if (payload.length > 0 &&
        (pcb.state == TcpState.established ||
         pcb.state == TcpState.fin_wait_1 ||
         pcb.state == TcpState.fin_wait_2))
    {
        if (seq == pcb.rcv_nxt)
        {
            size_t free_buf = TcpRecvBufSize - pcb.recv_buf.length;
            size_t n = payload.length < free_buf ? payload.length : free_buf;
            if (n > 0)
            {
                tcp_app_deliver(pcb, payload[0 .. n], rx_time);
                pcb.rcv_nxt += n;
            }
            // Splice in any contiguous OOO segments now waiting on rcv_nxt.
            uint spliced = drain_ooo(pcb);
            if (spliced > 0)
                pcb.readable_event = true;
            pcb.rcv_wnd = cast(uint)(TcpRecvBufSize - pcb.recv_buf.length);

            // Delayed ACK: piggyback on data we may emit, or flush in tick.
            // Force-ACK now if peer already had one delayed (every-other-segment)
            // or if there are still gaps (let peer know we received contiguous prefix).
            if (pcb.ack_pending || pcb.ooo_buf.length > 0)
            {
                send_segment_at(stack, pcb, TcpFlag.ack, pcb.snd_nxt, null);
                pcb.ack_pending = false;
            }
            else
            {
                pcb.ack_pending  = true;
                pcb.ack_deadline = getTime() + TcpDelayedAckMs.msecs;
            }
        }
        else
        {
            // Out-of-order: queue if room, then force-ACK to elicit retransmit.
            queue_ooo(pcb, seq, payload, rx_time);
            pcb.rcv_wnd = cast(uint)(TcpRecvBufSize - pcb.recv_buf.length);
            send_segment_at(stack, pcb, TcpFlag.ack, pcb.snd_nxt, null);
            pcb.ack_pending = false;
        }
    }

    // 7. FIN processing
    if (flags & TcpFlag.fin)
    {
        // FIN occupies one sequence past the payload.
        uint fin_seq = seq + cast(uint)payload.length;
        if (fin_seq == pcb.rcv_nxt)
        {
            pcb.rcv_nxt += 1;
            pcb.fin_seen = true;
            pcb.readable_event = true;      // app sees EOF
            send_segment_at(stack, pcb, TcpFlag.ack, pcb.snd_nxt, null);

            switch (pcb.state) with (TcpState)
            {
                case established:
                    pcb.state = close_wait;
                    log.info("c", pcb.id, " peer FIN -> close_wait (", pcb.remote, ")");
                    break;
                case fin_wait_1:
                    if (pcb.fin_sent && pcb.snd_una == pcb.snd_nxt)
                    {
                        pcb.state = time_wait;
                        pcb.time_wait_start = getTime();
                    }
                    else
                    {
                        pcb.state = closing;
                    }
                    break;
                case fin_wait_2:
                    pcb.state = time_wait;
                    pcb.time_wait_start = getTime();
                    break;
                case time_wait:
                    pcb.time_wait_start = getTime();
                    break;
                default:
                    break;
            }
            pcb.ack_pending = false;        // we just ACKed the FIN above
        }
    }

    // After processing, push out anything pending.
    transmit_pending(stack, pcb);
}


void spawn_child_from_listen(ref IPStack stack, TcpPcb* listener, ref const InetAddress src, ref const InetAddress dst, const TcpHeader* t, uint seq, uint wnd)
{
    if (listener.child_list.length >= TcpAcceptQueueMax * 2)
        return;     // refuse, drop SYN

    TcpPcb* child = alloc!TcpPcb();
    listener.child_list ~= child;
    tcp_register(child);                    // assigns id before any logging

    child.local  = dst;
    child.remote = src;
    child.parent = listener;
    child.snd_iss     = generate_iss();
    child.snd_una     = child.snd_iss;
    child.snd_nxt     = child.snd_iss + 1;          // SYN consumes one
    child.rcv_irs     = seq;
    child.rcv_nxt     = seq + 1;
    child.rcv_wnd     = TcpRecvBufSize;
    child.snd_wnd     = wnd;
    child.state       = TcpState.syn_received;
    child.rto_ms      = TcpInitialRtoMs;
    refresh_route(stack, child);  // sets send_mss from egress MTU
    parse_options(t, child);                // peer's MSS may lower send_mss further

    version (DebugTCP)
        log.trace("c", child.id, " accept (SYN) :", child.local.port, "<-", child.remote);

    send_segment_at(stack, child, TcpFlag.syn | TcpFlag.ack, child.snd_iss, null);
    start_rtt_sample(child, child.snd_nxt);
    child.last_send = getTime();
}


void remove_child(TcpPcb* parent, TcpPcb* child)
{
    foreach (i, c; parent.child_list[])
    {
        if (c is child)
        {
            parent.child_list.remove(i);
            break;
        }
    }
    foreach (i, c; parent.accept_queue[])
    {
        if (c is child)
        {
            parent.accept_queue.remove(i);
            break;
        }
    }
}


// Acceptable segment? RFC 793 §3.3 sequence-number check.
bool check_in_window(const TcpPcb* pcb, uint seq, size_t seg_len, ubyte flags) pure
{
    bool fin_set = (flags & TcpFlag.fin) != 0;
    size_t total_len = seg_len + (fin_set ? 1 : 0);
    if (total_len == 0)
    {
        if (pcb.rcv_wnd == 0)
            return seq == pcb.rcv_nxt;
        return seq_le(pcb.rcv_nxt, seq) && seq_lt(seq, pcb.rcv_nxt + pcb.rcv_wnd);
    }
    if (pcb.rcv_wnd == 0)
        return false;
    uint last = seq + cast(uint)total_len - 1;
    bool start_ok = seq_le(pcb.rcv_nxt, seq) && seq_lt(seq, pcb.rcv_nxt + pcb.rcv_wnd);
    bool last_ok  = seq_le(pcb.rcv_nxt, last) && seq_lt(last, pcb.rcv_nxt + pcb.rcv_wnd);
    return start_ok || last_ok;
}


// -------------------------------------------------------------------------
// Output

// Send IP+TCP segment with given seq, ack=pcb.rcv_nxt (if ACK flag), flags, data.
// `seq` is for the first byte of payload (or for SYN/FIN, that flag's sequence).
void send_segment_at(ref IPStack stack, TcpPcb* pcb, ubyte flags, uint seq, const(ubyte)[] data)
{
    ushort window = cast(ushort)(pcb.rcv_wnd > 0xFFFF ? 0xFFFF : pcb.rcv_wnd);
    uint ack_val = pcb.rcv_nxt;
    if (!(flags & TcpFlag.rst) && pcb.state != TcpState.syn_sent && pcb.state != TcpState.listen)
        flags |= TcpFlag.ack;

    // Advertise our chosen MSS in any SYN we send.
    ushort advertise_mss = (flags & TcpFlag.syn) ? pcb.send_mss : 0;

    version (DebugTCPProto)
        log.trace("c", pcb.id, " >> ", flags_str(flags), " seq=", seq, " ack=", ack_val, " len=", data.length, " wnd=", window);

    send_segment_raw(stack, pcb.local, pcb.remote,
                     seq, ack_val, flags, window, data, advertise_mss, pcb);

    // This segment carried an ACK -> our delayed-ACK debt is paid.
    if (flags & TcpFlag.ack)
        pcb.ack_pending = false;
}


// Build and emit a fully-specified TCP segment. Used both via PCB and for
// stateless RSTs to unknown 4-tuples. SYN segments include an MSS option;
// `advertise_mss` is the value to put in the option (caller's responsibility).
void send_segment_raw(ref IPStack stack, ref const InetAddress src, ref const InetAddress dst,
                      uint seq, uint ack_val, ubyte flags, ushort window, const(ubyte)[] data,
                      ushort advertise_mss = 0, TcpPcb* route = null)
{
    enum size_t max_packet = 1500;      // segment must already be sized to MSS
    size_t reserve = tcp_ip_headers(src.family) - TcpHeader.sizeof;
    BaseInterface egress = route ? route.route_egress : null;

    bool include_mss = (flags & TcpFlag.syn) != 0;
    size_t opt_len = include_mss ? 4 : 0;
    size_t tcp_total = TcpHeader.sizeof + opt_len + data.length;
    size_t total = reserve + tcp_total;
    assert(total <= max_packet, "TCP segment exceeds output buffer; MSS must be set correctly");
    if (total > max_packet)
        return;

    Packet* pkt = alloc_datagram(total);
    if (!pkt)
        return;
    ubyte[] buf = cast(ubyte[])pkt.payload;

    auto t = cast(TcpHeader*)(buf.ptr + reserve);
    t.src_port = nativeToBigEndian(src.port);
    t.dst_port = nativeToBigEndian(dst.port);
    t.seq = nativeToBigEndian(seq);
    t.ack = nativeToBigEndian(ack_val);
    ushort header_len = cast(ushort)(TcpHeader.sizeof + opt_len);
    t.data_offset = cast(ubyte)(header_len / 4);
    t.flags = flags;
    t.window = nativeToBigEndian(window);
    t.checksum[] = 0;
    t.urgent[] = 0;

    if (include_mss)
    {
        ushort mss = advertise_mss != 0 ? advertise_mss : cast(ushort)TcpEthernetMss;
        ubyte* opt = buf.ptr + reserve + TcpHeader.sizeof;
        opt[0] = TcpOptionKind.mss;
        opt[1] = 4;
        opt[2..4] = mss.nativeToBigEndian;
    }

    if (data.length > 0)
        buf[reserve + TcpHeader.sizeof + opt_len .. total] = data[];

    _held.sending = true;
    scope (exit) _held.sending = false;

    switch (src.family)
    {
        case AddressFamily.ipv4:
        {
            auto ip = cast(IPv4Header*)buf.ptr;
            ip.ver_ihl  = 0x45;
            ip.tos      = 0;
            ip.total_length = nativeToBigEndian(cast(ushort)total);
            ushort ip_id = next_ip_id();
            ip.ident = nativeToBigEndian(ip_id);
            ip.flags_frag[0] = 0x40;        // DF: required for PMTU Discovery
            ip.flags_frag[1] = 0;
            ip.ttl      = 64;
            ip.protocol = IPProtocol.tcp;
            ip.checksum[] = 0;
            ip.src      = src._a.ipv4.addr.b;
            ip.dst      = dst._a.ipv4.addr.b;
            ushort ihc = internet_checksum(buf[0 .. IPv4Header.sizeof]);
            ip.checksum = nativeToBigEndian(ihc);

            pkt.checksum_pending = true;
            if (egress)
                stack.output_v4_routed(pkt, egress, route.route_next_hop);
            else
                stack.output_v4(pkt);
            break;
        }

        static if (has!"inet6")
        {
            case AddressFamily.ipv6:
            {
                auto ip = cast(IPv6Header*)buf.ptr;
                ip.ver_tc_flow[] = 0;
                ip.ver_tc_flow[0] = 0x60;
                ip.payload_length = nativeToBigEndian(cast(ushort)tcp_total);
                ip.next_header = IPProtocol.tcp;
                ip.hop_limit = 64;
                ip.src_addr = src._a.ipv6.addr;
                ip.dst_addr = dst._a.ipv6.addr;

                pkt.checksum_pending = true;
                if (egress)
                    stack.output_v6_routed(pkt, egress, route.route_next_hop6);
                else
                    stack.output_v6(pkt, interface_for_scope(dst._a.ipv6.scope_id));
                break;
            }
        }

        case AddressFamily.ether:
        {
            MACAddress src_mac = MACAddress(src._a.ether.addr);
            MACAddress dst_mac = MACAddress(dst._a.ether.addr);
            ubyte[] ow = buf[reserve - ow_transport_header_size .. total];
            if (!write_ow_transport_header(ow, TransportProto.tcp, tcp_total))
                return packet_free(pkt);

            // the checksum covers the pseudo-header, so it is computed per emission
            void emit(EthernetStation s)
            {
                MACAddress use_src = src_mac ? src_mac : s.mac;
                ushort pseudo = pseudo_header_checksum_ether(use_src, dst_mac, IPProtocol.tcp, cast(ushort)tcp_total);
                t.checksum[] = 0;
                ushort cc = internet_checksum(buf[reserve .. total], pseudo);
                t.checksum = nativeToBigEndian(cc);

                StackPacket framed;
                ref h = framed.init!Ethernet(ow);
                h.dst = dst_mac;
                h.src = use_src;
                h.ether_type = EtherType.ow;
                s.forward(&framed.packet);
            }

            EthernetStation station = dyn_cast!EthernetStation(egress);
            if (!station && src_mac)
                station = find_ether_station(src_mac);
            if (!station)
                station = ether_neighbour_lookup(dst_mac);
            if (station)
                emit(station);
            else
            {
                // unknown egress: flood every segment; ingress learning pins it after
                foreach_ether_station((EthernetStation s) {
                    if (s.running)
                        emit(s);
                });
            }
            packet_free(pkt);
            break;
        }

        default:
            packet_free(pkt);
            break;
    }
}


// RFC 793 §3.4: respond to a packet for a non-existent connection.
void send_rst_for_unknown(ref IPStack stack, ref const InetAddress src, ref const InetAddress dst,
                          uint seq, uint ack, ubyte flags, size_t payload_len)
{
    ubyte rst_flags = TcpFlag.rst;
    uint  rst_seq;
    uint  rst_ack;

    if (flags & TcpFlag.ack)
    {
        // The original segment carried an ACK. Use its ACK value as our seq,
        // no ACK in our reply.
        rst_seq = ack;
        rst_ack = 0;
    }
    else
    {
        rst_seq = 0;
        rst_ack = seq + cast(uint)payload_len + ((flags & TcpFlag.syn) ? 1 : 0)
                                              + ((flags & TcpFlag.fin) ? 1 : 0);
        rst_flags |= TcpFlag.ack;
    }

    // Note: src/dst and addresses swap because we're replying.
    send_segment_raw(stack, dst, src, rst_seq, rst_ack, rst_flags, 0, null);
}


// Push as much of send_buf as the window and MSS allow.
void transmit_pending(ref IPStack stack, TcpPcb* pcb)
{
    if (pcb.state != TcpState.established && pcb.state != TcpState.close_wait)
        return;

    // Keep the cached egress + MSS in sync with the route table; if the route
    // disappeared, fall through and let send_segment_at hit the slow path.
    refresh_route(stack, pcb);

    uint in_flight = pcb.snd_nxt - pcb.snd_una;
    uint send_window = pcb.snd_wnd > in_flight ? pcb.snd_wnd - in_flight : 0;

    // Bytes available to send: those after snd_nxt in send_buf.
    uint sent_offset = pcb.snd_nxt - pcb.snd_una;
    if (sent_offset > pcb.send_buf.length)
        sent_offset = cast(uint)pcb.send_buf.length;
    uint queued = cast(uint)pcb.send_buf.length - sent_offset;

    if (send_window == 0)
    {
        // Arm persist timer if peer's window is closed and we have something
        // to send but nothing in flight (otherwise retransmit handles probing).
        if (pcb.snd_wnd == 0 && (queued > 0 || pcb.fin_pending) && pcb.snd_una == pcb.snd_nxt
            && pcb.persist_deadline.ticks == 0)
        {
            pcb.persist_rto_ms   = TcpInitialRtoMs;
            pcb.persist_deadline = getTime() + pcb.persist_rto_ms.msecs;
        }
        version (DebugTCP)
        {
            if (queued > 0)
                log.trace("c", pcb.id, " xmit stall queued=", queued, " in_flight=", in_flight, " peer_wnd=", pcb.snd_wnd);
        }
        return;
    }

    pcb.persist_deadline = MonoTime.init;       // window has space; persist not needed

    uint segs = 0;
    uint sent_bytes = 0;
    while (queued > 0 && send_window > 0)
    {
        uint chunk = queued;
        if (chunk > pcb.send_mss)
            chunk = pcb.send_mss;
        if (chunk > send_window)
            chunk = send_window;

        const(ubyte)[] slice = pcb.send_buf[sent_offset .. sent_offset + chunk];
        send_segment_at(stack, pcb, TcpFlag.psh, pcb.snd_nxt, slice);

        pcb.snd_nxt += chunk;
        start_rtt_sample(pcb, pcb.snd_nxt);
        sent_offset += chunk;
        queued      -= chunk;
        send_window -= chunk;
        ++segs;
        sent_bytes  += chunk;
        pcb.last_send = getTime();
    }

    version (DebugTCP)
    {
        if (segs > 0)
            log.trace("c", pcb.id, " xmit ", segs, " segs / ", sent_bytes, "B, queued=", queued, " in_flight=", pcb.snd_nxt - pcb.snd_una, " peer_wnd=", pcb.snd_wnd);
    }

    // All queued data sent, FIN requested -> emit FIN and transition.
    if (pcb.fin_pending && !pcb.fin_sent && queued == 0)
    {
        send_segment_at(stack, pcb, TcpFlag.fin | TcpFlag.ack, pcb.snd_nxt, null);
        pcb.snd_nxt   += 1;
        start_rtt_sample(pcb, pcb.snd_nxt);
        pcb.fin_sent   = true;
        pcb.state      = (pcb.state == TcpState.close_wait) ? TcpState.last_ack : TcpState.fin_wait_1;
        pcb.last_send  = getTime();
    }
}


// Diagnostic: tag a retransmit with which not-yet-implemented feature would
// have helped, so we can grep + count to measure the value of implementing
// SACK / TLP / Timestamps. See feature list at top of file.
//
//   needs=sack  -- in_flight > MSS, so multiple unacked segments behind the
//                  hole. Without SACK we recover one MSS per round-trip; with
//                  SACK we'd retransmit all gaps in a single shot.
//   needs=tlp   -- RTO fired on a tail-of-flight (single segment, first try).
//                  TLP would have probed at ~2*srtt and elicited the dup-ACKs
//                  needed for fast retransmit, recovering in ~1 RTT instead.
//   needs=ts    -- RTO floor was the binding constraint (rto stuck near floor
//                  because srtt is inflated by peer's delay-ACK). Accurate
//                  per-segment RTT samples would let srtt converge near true
//                  RTT and shrink rto safely.
void log_recovery_features_needed(TcpPcb* pcb, bool was_rto)
{
    // Handshake retransmits are "peer not answering", not loss recovery:
    // no RTT sample exists yet (TS irrelevant), no data in flight (TLP/SACK
    // irrelevant). Skip everything before established/close path.
    if (pcb.state == TcpState.syn_sent || pcb.state == TcpState.syn_received ||
        pcb.state == TcpState.listen   || pcb.state == TcpState.closed)
        return;

    uint in_flight = pcb.snd_nxt - pcb.snd_una;
    bool needs_sack = in_flight > pcb.send_mss;
    bool needs_tlp  = was_rto && pcb.retries == 1 && in_flight <= pcb.send_mss;
    // rto_ms was just doubled by the caller; the pre-doubled value is what
    // actually drove the timeout we just saw.
    bool needs_ts   = was_rto && (pcb.rto_ms / 2) >= TcpMinRtoMs;
    if (!needs_sack && !needs_tlp && !needs_ts)
        return;
    log.info("c", pcb.id, " recovery needs=",
             needs_sack ? "sack " : "",
             needs_tlp  ? "tlp "  : "",
             needs_ts   ? "ts"    : "");
}


// Retransmit the oldest unacked content (one MSS worth, or SYN/SYN-ACK).
void retransmit(ref IPStack stack, TcpPcb* pcb)
{
    refresh_route(stack, pcb);
    invalidate_rtt_sample(pcb);     // Karn

    log.info("c", pcb.id, " retransmit state=", pcb.state, " retries=", pcb.retries, " rto=", pcb.rto_ms, "ms snd_una=", pcb.snd_una, " snd_nxt=", pcb.snd_nxt, " egress=", pcb.route_egress ? pcb.route_egress.name[] : "<null>");

    final switch (pcb.state) with (TcpState)
    {
        case syn_sent:
            send_segment_at(stack, pcb, TcpFlag.syn, pcb.snd_iss, null);
            return;
        case syn_received:
            send_segment_at(stack, pcb, TcpFlag.syn | TcpFlag.ack, pcb.snd_iss, null);
            return;
        case established:
        case fin_wait_1:
        case fin_wait_2:
        case close_wait:
        case closing:
        case last_ack:
            resend(stack, pcb, false);
            return;
        case closed:
        case listen:
        case time_wait:
            return;     // nothing to retransmit
    }
}

// the first segment in flight, or everything
void resend(ref IPStack stack, TcpPcb* pcb, bool all)
{
    uint in_flight = pcb.snd_nxt - pcb.snd_una - pcb.fin_sent;
    for (uint offset = 0; offset < in_flight; offset += pcb.send_mss)
    {
        uint n = min(in_flight - offset, pcb.send_mss);
        send_segment_at(stack, pcb, TcpFlag.psh, pcb.snd_una + offset, pcb.send_buf[offset .. offset + n]);
        if (!all)
            return;
    }
    if (pcb.fin_sent)
        send_segment_at(stack, pcb, TcpFlag.fin, pcb.snd_nxt - 1, null);
}


// -------------------------------------------------------------------------
// RTT estimation (RFC 6298)

// Begin a sample if none is in flight. `expected_ack` is the value of
// pcb.snd_nxt after the segment was sent -- when ack >= expected_ack we
// know that segment has been acknowledged.
void start_rtt_sample(TcpPcb* pcb, uint expected_ack)
{
    if (pcb.rtt_send_time.ticks != 0)
        return;     // already sampling
    pcb.rtt_send_time = getTime();
    pcb.rtt_send_seq  = expected_ack;
}

// If a sample is in flight and the ACK covers it, fold the measurement
// into srtt/rttvar/rto.
void finish_rtt_sample(TcpPcb* pcb, uint ack, MonoTime now)
{
    if (pcb.rtt_send_time.ticks == 0)
        return;
    if (seq_lt(ack, pcb.rtt_send_seq))
        return;     // not yet covered

    Duration rtt = now - pcb.rtt_send_time;
    pcb.rtt_send_time = MonoTime();
    long ms_long = rtt.as!"msecs";
    if (ms_long <= 0) ms_long = 1;
    if (ms_long > TcpMaxRtoMs) ms_long = TcpMaxRtoMs;
    uint sample_ms = cast(uint)ms_long;

    if (pcb.srtt_ms == 0)
    {
        pcb.srtt_ms   = sample_ms;
        pcb.rttvar_ms = sample_ms / 2;
    }
    else
    {
        // rttvar = 3/4 rttvar + 1/4 |srtt - sample|
        uint absdiff = pcb.srtt_ms > sample_ms ? pcb.srtt_ms - sample_ms : sample_ms - pcb.srtt_ms;
        pcb.rttvar_ms = (pcb.rttvar_ms * 3 + absdiff) / 4;
        // srtt = 7/8 srtt + 1/8 sample
        pcb.srtt_ms = (pcb.srtt_ms * 7 + sample_ms) / 8;
    }

    // RTO = srtt + max(G, 4 rttvar), clamped to [TcpMinRtoMs, TcpMaxRtoMs]
    uint variance_term = pcb.rttvar_ms * 4;
    if (variance_term < TcpClockGranularityMs)
        variance_term = TcpClockGranularityMs;
    uint rto = pcb.srtt_ms + variance_term;
    if (rto < TcpMinRtoMs) rto = TcpMinRtoMs;
    if (rto > TcpMaxRtoMs) rto = TcpMaxRtoMs;
    pcb.rto_ms = rto;

    version (DebugTCPProto)
        log.trace("c", pcb.id, " rtt sample=", sample_ms, "ms srtt=", pcb.srtt_ms, " rttvar=", pcb.rttvar_ms, " rto=", pcb.rto_ms);
}

// Karn: if we retransmit, discard the current sample (we can't tell which
// transmission's ACK we're seeing).
void invalidate_rtt_sample(TcpPcb* pcb) pure
{
    pcb.rtt_send_time = MonoTime();
}


// -------------------------------------------------------------------------
// Out-of-order receive buffer

// Insert `payload` at sequence `seq` if it's strictly past rcv_nxt and we
// have room. Drops on overflow (peer will retransmit).
void queue_ooo(TcpPcb* pcb, uint seq, const(ubyte)[] payload, MonoTime rx_time)
{
    if (payload.length == 0)
        return;
    if (pcb.ooo_total_bytes + payload.length > TcpOoOMaxBytes)
        return;
    if (pcb.ooo_buf.length >= TcpOoOMaxSegs)
        return;

    // Don't bother if we already have a segment that fully covers this range.
    foreach (ref s; pcb.ooo_buf[])
    {
        if (seq_le(s.seq, seq) && seq_ge(s.seq + cast(uint)s.data.length, seq + cast(uint)payload.length))
            return;
    }

    TcpOooSeg s;
    s.seq = seq;
    s.rx_time = rx_time;
    s.data ~= payload;
    pcb.ooo_buf ~= s;
    pcb.ooo_total_bytes += cast(uint)payload.length;
}

// After advancing rcv_nxt, splice in any contiguous OOO segments and
// release them. Returns total bytes spliced.
uint drain_ooo(TcpPcb* pcb)
{
    uint spliced = 0;
    bool merged;
    do
    {
        merged = false;
        for (size_t i = 0; i < pcb.ooo_buf.length; ++i)
        {
            ref s = pcb.ooo_buf[i];
            uint s_end = s.seq + cast(uint)s.data.length;

            // Stale (entirely below rcv_nxt): drop.
            if (seq_le(s_end, pcb.rcv_nxt))
            {
                pcb.ooo_total_bytes -= cast(uint)s.data.length;
                s.data.clear();
                pcb.ooo_buf.remove(i);
                merged = true;
                break;
            }

            // Fully or partially adjacent to rcv_nxt: splice the new bytes.
            if (seq_le(s.seq, pcb.rcv_nxt) && seq_gt(s_end, pcb.rcv_nxt))
            {
                size_t skip = pcb.rcv_nxt - s.seq;
                size_t free_buf = TcpRecvBufSize - pcb.recv_buf.length;
                size_t new_bytes = s.data.length - skip;
                if (new_bytes > free_buf)
                    new_bytes = free_buf;
                if (new_bytes > 0)
                {
                    tcp_app_deliver(pcb, s.data[skip .. skip + new_bytes], s.rx_time);
                    pcb.rcv_nxt += cast(uint)new_bytes;
                    spliced     += cast(uint)new_bytes;
                }
                pcb.ooo_total_bytes -= cast(uint)s.data.length;
                s.data.clear();
                pcb.ooo_buf.remove(i);
                merged = true;
                break;
            }
        }
    } while (merged);
    return spliced;
}


// -------------------------------------------------------------------------
// Console

import manager.console.command : CommandState;
import manager.console.session : Session;
import manager.console.table : print_table, Table;
import urt.mem.temp : tconcat, tformat;

public CommandState tcp_print(Session session)
{
    if (_pcbs.length == 0)
    {
        session.write_line("No TCP connections");
        return null;
    }

    Table t;
    t.add_column("id");
    t.add_column("state");
    t.add_column("local");
    t.add_column("remote");
    t.add_column("mss",     Table.TextAlign.right);
    t.add_column("pwnd",    Table.TextAlign.right);
    t.add_column("snd",     Table.TextAlign.right);
    t.add_column("rcv",     Table.TextAlign.right);
    t.add_column("rto",     Table.TextAlign.right);
    t.add_column("srtt",    Table.TextAlign.right);
    t.add_column("rtry",    Table.TextAlign.right);
    t.add_column("ooo",     Table.TextAlign.right);

    foreach (pcb; _pcbs[])
    {
        t.add_row();
        t.cell(tconcat("c", pcb.id));
        t.cell(tconcat(pcb.state));
        t.cell(tconcat(pcb.local));
        t.cell(pcb.is_listener ? "*" : tconcat(pcb.remote));
        t.cell(tconcat(pcb.send_mss));
        t.cell(tconcat(pcb.snd_wnd));
        t.cell(tconcat(pcb.snd_nxt - pcb.snd_una, '/', cast(uint)pcb.send_buf.length));
        t.cell(tconcat(cast(uint)pcb.recv_buf.length, '/', pcb.rcv_wnd));
        t.cell(tconcat(pcb.rto_ms, "ms"));
        t.cell(pcb.srtt_ms ? tconcat(pcb.srtt_ms, "ms") : "-");
        t.cell(tconcat(pcb.retries));
        t.cell(pcb.ooo_buf.length ? tconcat(cast(uint)pcb.ooo_buf.length, '/', pcb.ooo_total_bytes, 'B') : "-");
    }

    return print_table(session, t);
}


// -------------------------------------------------------------------------
// Helpers

// Refresh the PCB's cached egress + next-hop + MSS if the route table has
// changed. Cheap to call before every send. Callers needing to know whether
// a route exists should check `pcb.route_egress !is null` afterwards.
void refresh_route(ref IPStack stack, TcpPcb* pcb)
{
    if (pcb.remote.family == AddressFamily.ether)
    {
        if (pcb.route_egress)
            return;
        EthernetStation station;
        if (!pcb.local.addr_any)
            station = find_ether_station(MACAddress(pcb.local._a.ether.addr));
        else
            station = ether_neighbour_lookup(MACAddress(pcb.remote._a.ether.addr));
        if (!station)
        {
            if (pcb.send_mss == 0)
                pcb.send_mss = TcpDefaultMss;   // flood path floor; corrected once the egress pins
            return;
        }
        set_pcb_egress(pcb, station);

        ushort link_mss = TcpEthernetMss;
        uint mtu = station.actual_mtu;
        enum uint ether_tcp_overhead = ow_transport_overhead + TcpHeader.sizeof;
        if (mtu > ether_tcp_overhead)
        {
            uint cap = mtu - ether_tcp_overhead;
            if (cap < link_mss)
                link_mss = cast(ushort)cap;
        }
        if (pcb.send_mss == 0 || link_mss < pcb.send_mss)
            pcb.send_mss = link_mss;
        return;
    }

    uint cur_gen = route_generation();
    if (pcb.route_gen == cur_gen && (pcb.route_egress || pcb.local_delivery))
        return;

    void adopt(R)(R r)
    {
        pcb.local_delivery = r.kind == R.Kind.local;
        set_pcb_egress(pcb, r.kind == R.Kind.forward ? r.out_iface : null);
        static if (is(R == RouteResult))
            pcb.route_next_hop = r.next_hop;
        else
            pcb.route_next_hop6 = r.next_hop;
    }

    pcb.route_gen = cur_gen;
    if (pcb.remote.family == AddressFamily.ipv4)
        adopt(stack.route_lookup_v4_dst(pcb.remote._a.ipv4.addr));
    else static if (has!"inet6")
        adopt(stack.route_lookup_v6_dst(pcb.remote._a.ipv6.addr, interface_for_scope(pcb.remote._a.ipv6.scope_id)));
    if (!pcb.route_egress && !pcb.local_delivery)
        return;

    // Derive local-side MSS from egress MTU. The smaller of this, peer's
    // advertised MSS, and the prior value wins (peer MSS is applied via
    // parse_options separately).
    uint headers = tcp_ip_headers(pcb.remote.family);
    uint mtu = pcb.route_egress ? pcb.route_egress.actual_mtu : 0;
    if (mtu <= headers || mtu > 1500)
        mtu = 1500;
    if (pcb.send_mss == 0 || mtu - headers < pcb.send_mss)
        pcb.send_mss = cast(ushort)(mtu - headers);
}

uint tcp_ip_headers(AddressFamily family) pure
{
    static if (has!"inet6")
        if (family == AddressFamily.ipv6)
            return IPv6Header.sizeof + TcpHeader.sizeof;
    return IPv4Header.sizeof + TcpHeader.sizeof;
}


void parse_options(const TcpHeader* t, TcpPcb* pcb)
{
    size_t hdr_len = t.data_offset * 4;
    if (hdr_len <= TcpHeader.sizeof)
        return;
    const(ubyte)[] opts = (cast(const(ubyte)*)t)[TcpHeader.sizeof .. hdr_len];

    size_t i = 0;
    while (i < opts.length)
    {
        ubyte kind = opts[i];
        if (kind == TcpOptionKind.end_of_options)
            break;
        if (kind == TcpOptionKind.nop)
        {
            ++i;
            continue;
        }
        if (i + 1 >= opts.length)
            break;
        ubyte olen = opts[i + 1];
        if (olen < 2 || i + olen > opts.length)
            break;

        if (kind == TcpOptionKind.mss && olen == 4)
        {
            ushort mss = opts[i + 2 .. i + 4][0..2].bigEndianToNative!ushort;
            version (DebugTCPProto)
                log.trace("c", pcb.id, " opt peer mss=", mss);
            if (mss > 0 && mss < pcb.send_mss)
                pcb.send_mss = mss;
        }
        // Other options ignored (we don't negotiate window scale, SACK, timestamp).
        i += olen;
    }
}


// Compact one-line flag string for logging. e.g. "SA" for SYN|ACK.
const(char)[] flags_str(ubyte f) @nogc nothrow
{
    static char[8] buf;
    size_t n = 0;
    if (f & TcpFlag.fin) buf[n++] = 'F';
    if (f & TcpFlag.syn) buf[n++] = 'S';
    if (f & TcpFlag.rst) buf[n++] = 'R';
    if (f & TcpFlag.psh) buf[n++] = 'P';
    if (f & TcpFlag.ack) buf[n++] = 'A';
    if (f & TcpFlag.urg) buf[n++] = 'U';
    if (f & TcpFlag.ece) buf[n++] = 'E';
    if (f & TcpFlag.cwr) buf[n++] = 'C';
    if (n == 0) buf[n++] = '-';
    return buf[0 .. n];
}


TcpPcb* find_pcb_4tuple(ref const InetAddress local, ref const InetAddress remote)
{
    foreach (p; _pcbs[])
    {
        if (p.is_listener) continue;
        if (p.local.family != local.family) continue;
        if (p.local.port  != local.port) continue;
        if (p.remote.port != remote.port) continue;
        if (!admits(p.remote, remote)) continue;
        if (!p.local.addr_any && !admits(p.local, local)) continue;
        return p;
    }
    return null;
}

TcpPcb* find_listener(ref const InetAddress local)
{
    foreach (p; _pcbs[])
    {
        if (!p.is_listener) continue;
        if (p.local.family != local.family) continue;
        if (p.local.port != local.port) continue;
        if (!p.local.addr_any && !admits(p.local, local)) continue;
        return p;
    }
    return null;
}

bool admits(ref const InetAddress bound, ref const InetAddress address) pure
{
    if (!bound.same_addr(address))
        return false;
    static if (has!"inet6")
        if (address.family == AddressFamily.ipv6 && address._a.ipv6.addr.is_link_local)
            return bound._a.ipv6.scope_id == 0 || bound._a.ipv6.scope_id == address._a.ipv6.scope_id;
    return true;
}


public void free_pcb(TcpPcb* pcb)
{
    if (pcb.parent !is null)
        remove_child(pcb.parent, pcb);
    set_pcb_egress(pcb, null);
    pcb.send_buf.clear();
    pcb.recv_buf.clear();
    pcb.accept_queue.clear();
    pcb.child_list.clear();
    foreach (ref s; pcb.ooo_buf[])
        s.data.clear();
    pcb.ooo_buf.clear();
    free(pcb);
}


// Sequence number arithmetic (modular 32-bit).
bool seq_lt(uint a, uint b) pure => cast(int)(a - b) < 0;
bool seq_le(uint a, uint b) pure => cast(int)(a - b) <= 0;
bool seq_gt(uint a, uint b) pure => cast(int)(a - b) > 0;
bool seq_ge(uint a, uint b) pure => cast(int)(a - b) >= 0;


// Produce an initial sequence number. Not cryptographic; sufficient as a
// monotonic-with-jitter start point.
uint generate_iss()
{
    MonoTime now = getTime();
    return cast(uint)(now.ticks >> 8) ^ 0xA3B75D17;
}

// our own definition, not an RFC one: [src:6][dst:6][0][protocol][length:2]
ushort pseudo_header_checksum_ether(MACAddress src, MACAddress dst, ubyte protocol, ushort transport_length) pure
{
    ubyte[16] ph = void;
    ph[0 .. 6]   = src.b;
    ph[6 .. 12]  = dst.b;
    ph[12]       = 0;
    ph[13]       = protocol;
    ph[14 .. 16] = transport_length.nativeToBigEndian;
    return internet_checksum(ph[]);
}


// TODO: udp_output/udp_input converge on this once UdpPcb adopts InetAddress addressing.
ushort transport_pseudo_checksum(ref const InetAddress src, ref const InetAddress dst, ubyte protocol, ushort transport_length) pure
{
    switch (src.family)
    {
        case AddressFamily.ipv4:
            return pseudo_header_checksum_v4(src._a.ipv4.addr, dst._a.ipv4.addr, protocol, transport_length);

        case AddressFamily.ether:
            return pseudo_header_checksum_ether(MACAddress(src._a.ether.addr), MACAddress(dst._a.ether.addr), protocol, transport_length);

        default:
            return 0;
    }
}


unittest
{
    static immutable ubyte[] request = ['p', 'i', 'n', 'g'];

    IPStack stack;
    InetAddress[2] addresses = [InetAddress(IPAddr.loopback, 80), InetAddress(IPv6Addr.loopback, 80)];
    foreach (address; addresses[0 .. 1 + has!"inet6"])
    foreach (simultaneous; 0 .. 2)
    {
        TcpPcb*[3] pcbs;
        foreach (ref pcb; pcbs[0 .. 2])
        {
            pcb = alloc!TcpPcb();
            pcb.handle = 1;
        }
        scope (exit)
        {
            foreach (pcb; pcbs)
            {
                tcp_unregister(pcb);
                free_pcb(pcb);
            }
        }
        void exchange()
        {
            foreach (_; 0 .. 8)
                _held.deliver();
        }

        TcpPcb* listener = pcbs[0], client = pcbs[1];
        listener.local = address;
        tcp_listen(listener);
        client.local = address;
        client.local.port = 5000;
        client.remote = address;
        assert(tcp_connect(stack, client) && client.state == TcpState.syn_sent);
        exchange();
        assert(client.state == TcpState.established && tcp_accept(listener, pcbs[2]));
        TcpPcb* server = pcbs[2];
        server.handle = 1;
        assert(server.remote == client.local);

        ubyte[8] buffer;
        assert(tcp_send_data(stack, client, request) == 4);
        exchange();
        assert(tcp_recv_data(server, buffer) == 4 && buffer[0 .. 4] == request);
        tcp_close(stack, client);
        if (!simultaneous)
        {
            exchange();
            assert(server.state == TcpState.close_wait && client.state == TcpState.fin_wait_2);
        }
        tcp_close(stack, server);
        exchange();
        assert(client.state == TcpState.time_wait && server.state == (simultaneous ? TcpState.time_wait : TcpState.closed));
        assert(!_held._first, "both ends go quiet");
    }
}

version (unittest) private
{
    import manager.base : ObjectFlags;
    import manager.collection : CID, Collection, collection_type_info;
    import manager.expression : NamedArgument;
    import urt.array : Array;

    struct SentSegment
    {
        uint seq;
        ushort length;
        ubyte flags;
    }

    class TcpTestLink : EthernetStation
    {
        enum type_name = "tcp-test-link";
    nothrow @nogc:

        Array!ubyte sent;
        Array!SentSegment log;

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!TcpTestLink, id, flags);
            _state = State.running;
        }
        override void medium_tx(Packet* packet)
        {
            sent = cast(const(ubyte)[])packet.data;
            packet_free(packet);
            size_t header = sent[0] >> 4 == 6 ? 40 : 20;
            const t = cast(const(TcpHeader)*)(sent.ptr + header);
            log ~= SentSegment(bigEndianToNative!uint(t.seq), cast(ushort)(sent.length - header - t.data_offset * 4), t.flags);
        }
    }
}

unittest
{
    import protocol.ip.address : IPAddress;
    import protocol.ip.route : IPRoute;

    enum IPAddr own = IPAddr(192, 0, 2, 1);
    enum IPAddr peer = IPAddr(192, 0, 2, 2);

    IPStack stack;
    ubyte[6] mac = [2, 0, 0, 0, 0, 2];
    TcpTestLink link = Collection!TcpTestLink().create("tcp4-test");
    IPAddress address = Collection!IPAddress().create("tcp4-test", ObjectFlags.none, NamedArgument("address", IPNetworkAddress(own, 24)), NamedArgument("interface", cast(BaseInterface)link));
    IPRoute route = Collection!IPRoute().create("tcp4-test", ObjectFlags.none, NamedArgument("destination", IPNetworkAddress(peer, 32)), NamedArgument("out-interface", cast(BaseInterface)link));
    stack.neighbour_v4_cache.learn(peer, link, mac[]);
    TcpPcb* pcb = alloc!TcpPcb();
    scope (exit)
    {
        tcp_unregister(pcb);
        free_pcb(pcb);
        route.destroy();
        address.destroy();
        link.destroy();
    }

    void receive(ubyte flags, uint ack, ushort window)
    {
        TcpHeader t;
        t.src_port = nativeToBigEndian(ushort(80));
        t.dst_port = nativeToBigEndian(ushort(5001));
        t.seq = nativeToBigEndian(flags & TcpFlag.syn ? 0 : 1);
        t.ack = nativeToBigEndian(ack);
        t.data_offset = 5;
        t.flags = flags;
        t.window = nativeToBigEndian(window);
        link.log.clear();
        tcp_segment_input(stack, InetAddress(peer, 0), InetAddress(own, 0), (cast(const(ubyte)*)&t)[0 .. TcpHeader.sizeof], getTime(), true);
    }
    void fragmentation_needed(ushort mtu)
    {
        align(uint.sizeof) ubyte[IPv4Header.sizeof + 8 + IPv4Header.sizeof + 8] error;
        auto outer = cast(IPv4Header*)error.ptr;
        outer.ver_ihl = 0x45;
        outer.total_length = nativeToBigEndian(cast(ushort)error.length);
        outer.protocol = IPProtocol.icmp;
        outer.src = IPAddr(192, 0, 2, 254).b;
        outer.dst = own.b;
        ubyte[] message = error[IPv4Header.sizeof .. $];
        message[0] = IcmpType.dest_unreachable;
        message[1] = IcmpDestUnreachableCode.frag_needed;
        message[6 .. 8] = nativeToBigEndian(mtu);
        message[8 .. $] = link.sent[0 .. IPv4Header.sizeof + 8];
        message[2 .. 4] = nativeToBigEndian(internet_checksum(message));
        StackPacket packet;
        packet.init!Ethernet(error[]);
        link.log.clear();
        icmp_input(stack, &packet.packet, link);
    }

    pcb.local = InetAddress(IPAddr.any, 5001);
    pcb.remote = InetAddress(peer, 80);
    assert(tcp_connect(stack, pcb));
    receive(TcpFlag.syn | TcpFlag.ack, pcb.snd_nxt, 8192);
    assert(pcb.state == TcpState.established);

    static immutable ubyte[4000] bulk;
    uint start = pcb.snd_nxt;
    receive(TcpFlag.ack, start, 1000);
    assert(tcp_send_data(stack, pcb, bulk) == 4000);
    retransmit(stack, pcb);
    assert(link.log.length == 2 && link.log[0].length == 1000 && link.log[1] == link.log[0], "a resend never runs into data not sent yet");
    receive(TcpFlag.ack, start, 8192);
    assert(link.log.length == 3 && link.log[0] == SentSegment(start + 1000, 1460, TcpFlag.psh | TcpFlag.ack));

    receive(TcpFlag.ack, start, 0);
    fragmentation_needed(1400);
    assert(link.log.length == 3 && pcb.snd_una == start && pcb.snd_nxt == start + 4000 && pcb.rtt_send_time == MonoTime());
    foreach (i, ref segment; link.log[])
        assert(segment.seq == start + i * 1360 && segment.length == (i < 2 ? 1360 : 1280), "resent whole at the new size, window or not");

    receive(TcpFlag.ack, start + 2920, 0);
    assert(pcb.snd_una == start + 2920 && pcb.send_buf.length == 1080, "data sent before the change can still be acknowledged");

    receive(TcpFlag.ack, start + 2920, 8192);
    link.log.clear();
    tcp_close(stack, pcb);
    assert(pcb.state == TcpState.fin_wait_1 && link.log.length == 1);
    fragmentation_needed(1040);
    assert(link.log.length == 3 && link.log[0] == SentSegment(start + 2920, 1000, TcpFlag.psh | TcpFlag.ack) && link.log[1].length == 80);
    assert(link.log[2] == SentSegment(start + 4000, 0, TcpFlag.fin | TcpFlag.ack));
    receive(TcpFlag.ack, start + 4001, 8192);
    assert(pcb.state == TcpState.fin_wait_2 && pcb.send_buf.length == 0);
    fragmentation_needed(900);
    assert(link.log.length == 0);
}

static if (has!"inet6") unittest
{
    import protocol.ip.address : IPv6Address;
    import protocol.ip.icmp6 : Icmp6Type, icmp6_input;

    enum IPv6Addr own = IPv6AddrLit!"fe80::1";
    enum IPv6Addr peer = IPv6AddrLit!"fe80::2";

    IPStack stack;
    ubyte[6] mac = [2, 0, 0, 0, 0, 2];
    TcpTestLink[2] links;
    IPv6Address[2] addresses;
    foreach (i; 0 .. 2)
    {
        const(char)[] name = i ? "tcp6-test-b" : "tcp6-test-a";
        links[i] = Collection!TcpTestLink().create(name);
        addresses[i] = Collection!IPv6Address().create(name, ObjectFlags.none, NamedArgument("address", IPv6NetworkAddress(own, 64)), NamedArgument("interface", cast(BaseInterface)links[i]));
        stack.neighbour_v6_cache.learn(peer, links[i], mac[]);
    }
    TcpPcb*[3] pcbs;
    foreach (ref pcb; pcbs[0 .. 2])
    {
        pcb = alloc!TcpPcb();
        pcb.handle = 1;
    }
    TcpPcb* scoped = pcbs[0], listener = pcbs[1];
    scope (exit)
    {
        foreach (pcb; pcbs)
        {
            tcp_unregister(pcb);
            free_pcb(pcb);
        }
        foreach (i; 0 .. 2)
        {
            addresses[i].destroy();
            links[i].destroy();
        }
    }

    void receive(TcpTestLink link, ushort from, ushort to, ubyte flags, uint seq, uint ack, const(ubyte)[] payload = null, bool spoil = false)
    {
        align(uint.sizeof) ubyte[IPv6Header.sizeof + TcpHeader.sizeof + 8] data;
        ubyte[] bytes = data[0 .. IPv6Header.sizeof + TcpHeader.sizeof + payload.length], segment = bytes[IPv6Header.sizeof .. $];
        auto ip = cast(IPv6Header*)bytes.ptr;
        ip.ver_tc_flow[0] = 0x60;
        ip.payload_length = nativeToBigEndian(cast(ushort)segment.length);
        ip.next_header = IPProtocol.tcp;
        ip.src_addr = peer;
        ip.dst_addr = own;
        auto t = cast(TcpHeader*)segment.ptr;
        t.src_port = nativeToBigEndian(from);
        t.dst_port = nativeToBigEndian(to);
        t.seq = nativeToBigEndian(seq);
        t.ack = nativeToBigEndian(ack);
        t.data_offset = 5;
        t.flags = flags;
        t.window = nativeToBigEndian(ushort(8192));
        segment[TcpHeader.sizeof .. $] = payload[];
        t.checksum = nativeToBigEndian(cast(ushort)(internet_checksum(segment, pseudo_header_checksum_v6(ip.src, ip.dst, cast(uint)segment.length, IPProtocol.tcp)) ^ spoil));
        StackPacket packet;
        packet.init!Ethernet(bytes);
        foreach (l; links)
            l.log.clear();
        tcp_input6(stack, &packet.packet, IPv6Header.sizeof, link);
    }

    scoped.local = InetAddress(IPv6Addr.any, 5001);
    scoped.remote = InetAddress(peer, 80);
    assert(!tcp_connect(stack, scoped), "a link-local peer needs a zone");
    scoped.remote = InetAddress(IPv6AddrLit!"ff02::1", 80, 0, links[1].scope_id);
    assert(!tcp_connect(stack, scoped));
    scoped.remote = InetAddress(peer, 80, 0, links[1].scope_id);
    assert(tcp_connect(stack, scoped));
    assert(links[0].log.length == 0 && links[1].log.length == 1 && links[1].log[0].flags == TcpFlag.syn);
    const syn = cast(const(IPv6Header)*)links[1].sent.ptr;
    assert(syn.src_addr == own && syn.dst_addr == peer);
    assert(scoped.local == InetAddress(own, 5001, 0, links[1].scope_id));

    receive(links[0], 80, 5001, TcpFlag.syn | TcpFlag.ack, 0, scoped.snd_nxt);
    assert(scoped.state == TcpState.syn_sent && (links[0].log[0].flags & TcpFlag.rst), "the same address on another link is another host");
    receive(links[1], 80, 5001, TcpFlag.syn | TcpFlag.ack, 0, scoped.snd_nxt, null, true);
    assert(scoped.state == TcpState.syn_sent, "bad checksum");
    receive(links[1], 80, 5001, TcpFlag.syn | TcpFlag.ack, 0, scoped.snd_nxt);
    assert(scoped.state == TcpState.established);

    static immutable ubyte[1440] bulk;
    assert(tcp_send_data(stack, scoped, bulk) == 1440 && links[1].sent.length == 1500);

    void too_big(TcpTestLink link, uint mtu)
    {
        align(uint.sizeof) ubyte[IPv6Header.sizeof + 8 + IPv6Header.sizeof + 8] error;
        auto outer = cast(IPv6Header*)error.ptr;
        outer.ver_tc_flow[0] = 0x60;
        outer.payload_length = nativeToBigEndian(ushort(error.length - IPv6Header.sizeof));
        outer.next_header = IPProtocol.icmp6;
        outer.src_addr = peer;
        outer.dst_addr = own;
        ubyte[] message = error[IPv6Header.sizeof .. $];
        message[0] = Icmp6Type.packet_too_big;
        message[4 .. 8] = nativeToBigEndian(mtu);
        message[8 .. $] = links[1].sent[0 .. IPv6Header.sizeof + 8];
        message[2 .. 4] = nativeToBigEndian(internet_checksum(message, pseudo_header_checksum_v6(outer.src, outer.dst, cast(uint)message.length, IPProtocol.icmp6)));
        StackPacket packet;
        packet.init!Ethernet(error[]);
        links[1].log.clear();
        icmp6_input(stack, &packet.packet, IPv6Header.sizeof, link);
    }
    too_big(links[0], 1400);
    assert(scoped.send_mss == 1440 && links[1].log.length == 0, "an error on another link is about another connection");
    too_big(links[1], 1400);
    assert(scoped.send_mss == 1340 && links[1].log.length == 2 && links[1].log[1].length == 100);
    too_big(links[1], 600);
    assert(scoped.send_mss == 1220 && links[1].log.length == 2 && links[1].log[1].length == 220, "never below the minimum IPv6 MTU");

    static immutable ubyte[] request = ['p', 'i', 'n', 'g'], reply = ['p', 'o', 'n', 'g'];
    listener.local = InetAddress(IPv6Addr.any, 80);
    tcp_listen(listener);
    receive(links[1], 6000, 80, TcpFlag.syn, 100, 0);
    assert(links[0].log.length == 0 && links[1].log[0].flags == (TcpFlag.syn | TcpFlag.ack));
    uint ours = links[1].log[0].seq + 1;
    receive(links[0], 6000, 80, TcpFlag.ack, 101, ours);
    assert(!tcp_accept(listener, pcbs[2]), "the handshake stays on its link");
    receive(links[1], 6000, 80, TcpFlag.ack, 101, ours);
    assert(tcp_accept(listener, pcbs[2]));
    TcpPcb* accepted = pcbs[2];
    accepted.handle = 1;
    assert(accepted.local == InetAddress(own, 80, 0, links[1].scope_id) && accepted.remote == InetAddress(peer, 6000, 0, links[1].scope_id));

    ubyte[8] buffer;
    receive(links[1], 6000, 80, TcpFlag.ack, 101, ours, request);
    assert(tcp_recv_data(accepted, buffer) == 4 && buffer[0 .. 4] == request);
    assert(tcp_send_data(stack, accepted, reply) == 4 && links[1].sent[$ - 4 .. $] == reply);
    receive(links[1], 6000, 80, TcpFlag.ack | TcpFlag.fin, 105, ours + 4);
    assert(accepted.state == TcpState.close_wait);
    tcp_close(stack, accepted);
    receive(links[1], 6000, 80, TcpFlag.ack, 106, ours + 5);
    assert(accepted.state == TcpState.closed);
}
