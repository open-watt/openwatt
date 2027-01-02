module driver.linux.bridge;

version (KernelMirror):
version (bridge):

// Kernel-bridge offload (docs/LINUX_DATAPLANE.md Phase 3). When an OpenWatt
// BridgeInterface has >=2 kernel-netdev members (LinuxRawEthernet), build a real
// Linux bridge br-<name>, enslave those members so the KERNEL switches them in
// the data plane, idle their userspace RX, and keep one AF_PACKET "CPU port" on
// br-<name> as OpenWatt's window for L3 / management / sniffing. OpenWatt is the
// control plane; the kernel is the data plane.
//
// Non-netdev members (Modbus/CAN ...) stay software-switched on the bridge.
// Exotic traffic crosses the kernel segment OW-encapsulated: the bridge's
// EthernetStation wraps it into ordinary ethernet frames before they reach this
// conduit, and OW frames drained from the CPU socket decap at the bridge's
// attachment. This module only ever sees ethernet frames.
//
// Ownership discipline (mirrors RTPROT_OPENWATT for routes): we only ever delete
// br-* we created and only detach members we enslaved -- tracked in the ledger.

import urt.array;
import urt.endian;
import urt.log;
import urt.mem;
import urt.result;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.features;
import manager.plugin;

import router.iface;
import router.iface.bridge;
import router.iface.checksum : complete_checksum;
import router.iface.ethernet : EthernetStation, encode_ethernet_header;

import driver.linux.ethernet : LinuxRawEthernet;
import driver.linux.netlink_write;
import driver.linux.raw;

static if (has!"ip_stack")
    import protocol.ip.linux_mirror : mirror_refresh_interface;

nothrow @nogc:


struct LinuxBridgeOffloadModule
{
    mixin DeclareStaticModule!"interface.bridge.linux";
    static __gshared LinuxBridgeOffloadModule module_state;
nothrow @nogc:

    void init()
    {
        register_object_state_handler(&on_object_state);
        register_bridge_offload_hooks(&on_ports_changed, &on_cpu_promisc_changed);
    }

    void deinit()
    {
        unregister_object_state_handler(&on_object_state);
        register_bridge_offload_hooks(null, null);
    }

    void update()
    {
        foreach (o; _offloads[])
        {
            if (!o.engaged || !o.cpu.valid)
                continue;
            drain_cpu(o);
        }
    }

private:

    struct Offload
    {
    nothrow @nogc:
        BridgeInterface bridge;
        int br_ifindex;
        RawAdapter cpu;
        Array!LinuxRawEthernet netdevs;
        bool engaged;

        // CpuPortSink: frame an ethernet packet to the wire and push it into the
        // kernel-switched segment. Exotic packets are OW-encapsulated at the
        // bridge's station before they reach this sink, so only ethernet frames
        // arrive here. Anything else is a routing bug upstream.
        int inject(const(Packet)* packet)
        {
            debug assert(packet.type == PacketType.ethernet);
            if (packet.type != PacketType.ethernet)
                return -1;

            align(2) ubyte[1522] buffer = void;
            size_t header_len = encode_ethernet_header(packet, buffer[]);
            if (packet.data.length > buffer.length - header_len)
                return -1;
            ubyte[] frame = buffer[0 .. header_len + packet.data.length];
            frame[header_len .. $] = cast(const(ubyte)[])packet.data[];
            if (packet.checksum_pending)
                complete_checksum(frame[header_len .. $], cast(EtherType)packet.eth.ether_type);
            return cpu.send(frame) ? 0 : -1;
        }
    }

    Array!(Offload*) _offloads;

    Offload* find(BridgeInterface bridge)
    {
        foreach (o; _offloads[])
            if (o.bridge is bridge)
                return o;
        return null;
    }

    void on_object_state(ActiveObject obj, StateSignal sig)
    {
        if (!dyn_cast!EthernetStation(obj))
            return;
        if (BridgeInterface bridge = dyn_cast!BridgeInterface(obj))
        {
            final switch (sig)
            {
                case StateSignal.online:
                    engage(bridge);
                    break;
                case StateSignal.offline:
                    disengage(bridge);
                    break;
                case StateSignal.destroyed:
                    disengage(bridge, true);
                    break;
                case StateSignal.link_up:
                case StateSignal.link_down:
                    break;
            }
        }

        // a bridge can itself be a member of another
        foreach (b; Collection!BridgeInterface().values)
        {
            foreach (i; 0 .. b.member_count)
                if (b.member_iface(i) is obj)
                {
                    g_app.cancel(&sync_ports);
                    g_app.schedule(getTime(), &sync_ports);
                    return;
                }
        }
    }

    void sync_ports(MonoTime)
    {
        foreach (bridge; Collection!BridgeInterface().values)
            if (bridge.running)
                on_ports_changed(bridge);
    }

    void on_ports_changed(BridgeInterface bridge)
    {
        Offload* o = find(bridge);
        if (!o)
        {
            engage(bridge);
            return;
        }
        size_t count;
        bool software_ethernet;
        foreach (i; 0 .. bridge.member_count)
        {
            auto member = bridge.member_iface(i);
            if (!member || !member.running)
                continue;
            if (dyn_cast!LinuxRawEthernet(member))
                ++count;
            else if (dyn_cast!EthernetStation(member))
                software_ethernet = true;
        }
        if (count < 2 || software_ethernet || bridge.software_only)
        {
            disengage(bridge);
            return;
        }
        for (size_t i = o.netdevs.length; i-- > 0;)
        {
            auto eth = o.netdevs[i];
            bool present;
            foreach (j; 0 .. bridge.member_count)
                present |= bridge.member_iface(j) is eth && eth.running;
            if (present)
                continue;
            o.netdevs.remove(i);
            int index = netlink_ifindex(eth.adapter);
            if (index)
                netlink_set_master(index, 0);
            bridge.set_member_offloaded(eth, false);
            eth.set_enslaved(false);
        }
        foreach (i; 0 .. bridge.member_count)
        {
            auto eth = dyn_cast!LinuxRawEthernet(bridge.member_iface(i));
            if (!eth || !eth.running)
                continue;
            bool present;
            foreach (existing; o.netdevs[])
                present |= existing is eth;
            if (!present)
                enslave(o, eth);
        }
        cpu_set_promisc(o);
    }

    void on_cpu_promisc_changed(BridgeInterface bridge)
    {
        if (Offload* o = find(bridge))
            cpu_set_promisc(o);
    }

    void engage(BridgeInterface bridge)
    {
        if (!bridge.running || find(bridge))
            return;     // already engaged

        if (bridge.software_only)
        {
            log_info(ModuleName, "bridge '", bridge.name[], "': not offloaded, as VLAN filtering, RSTP and DHCP snooping are done in software");
            return;
        }

        // qualify: >=2 netdev members, and no software ethernet members -- the
        // kernel segment can't forward to those (the CPU port only dispatches
        // locally), so offloading would silently split the bridge
        size_t netdev_members = 0;
        foreach (i; 0 .. bridge.member_count)
        {
            BaseInterface m = bridge.member_iface(i);
            if (!m || !m.running)
                continue;
            if (dyn_cast!LinuxRawEthernet(m))
                ++netdev_members;
            else if (dyn_cast!EthernetStation(m))
            {
                log_info(ModuleName, "bridge '", bridge.name[], "': software ethernet member '", m.name[], "' prevents kernel offload");
                return;
            }
        }
        if (netdev_members < 2)
            return;

        char[15] nb = void;
        const(char)[] brname = make_br_name(bridge.name[], nb);

        int r = netlink_add_bridge(brname, bridge.mac.b);
        if (r != 0 && r != -17 /* -EEXIST: adopt a leftover from a prior run */)
        {
            log_error(ModuleName, "bridge '", bridge.name[], "': failed to create kernel bridge ", brname, " (", r, ")");
            return;
        }

        int br_ifindex = netlink_ifindex(brname);
        if (br_ifindex == 0)
        {
            log_error(ModuleName, "bridge '", bridge.name[], "': created ", brname, " but can't resolve its ifindex");
            return;
        }

        Offload* o = alloc!Offload();
        o.bridge = bridge;
        o.br_ifindex = br_ifindex;
        _offloads ~= o;

        foreach (i; 0 .. bridge.member_count)
        {
            if (LinuxRawEthernet eth = dyn_cast!LinuxRawEthernet(bridge.member_iface(i)))
                if (eth.running)
                    enslave(o, eth);
        }

        netlink_set_link_up(br_ifindex, true);

        StringResult or = o.cpu.open(brname, false);   // non-promisc; sniffers flip it on demand
        if (or.failed)
        {
            // kernel switching still works; we just have no CPU window. Log and run degraded.
            log_error(ModuleName, "bridge '", bridge.name[], "': CPU port open(", brname, ") failed: ", or.message);
        }
        else
        {
            cpu_set_promisc(o);
            bridge.attach_cpu_port(&o.inject);
        }

        o.engaged = true;

        // The bridge now owns a kernel netdev; let the IP mirror place its IP/routes
        // on br-<name> (they exist already and won't otherwise re-trigger a push).
        bridge.set_kernel_ifindex(br_ifindex);
        static if (has!"ip_stack")
            mirror_refresh_interface(bridge);

        log_info(ModuleName, "bridge '", bridge.name[], "' offloaded to kernel ", brname, " (", netdev_members, " ports)");
    }

    void disengage(BridgeInterface bridge, bool force = false)
    {
        size_t idx = size_t.max;
        Offload* o;
        foreach (i, e; _offloads[])
        {
            if (e.bridge is bridge)
            {
                o = e;
                idx = i;
                break;
            }
        }
        if (!o)
            return;

        // deleting the bridge releases every port at once, with its addresses and routes
        int r = netlink_del_link(o.br_ifindex);
        if (r != 0 && r != -19 /* -ENODEV */)
        {
            log_error(ModuleName, "bridge '", bridge.name[], "': failed to delete its kernel bridge (", r, ")");
            if (!force)
                return;
        }

        bridge.detach_cpu_port();
        bridge.set_kernel_ifindex(0);
        o.cpu.close();

        foreach (eth; o.netdevs[])
        {
            if (r != 0)
                netlink_set_master(netlink_ifindex(eth.adapter), 0);
            bridge.set_member_offloaded(eth, false);
            eth.set_enslaved(false);
        }

        o.netdevs.clear();
        _offloads.removeSwapLast(idx);
        free(o);

        log_info(ModuleName, "bridge '", bridge.name[], "' offload torn down");
    }

    void enslave(Offload* o, LinuxRawEthernet eth)
    {
        int mi = netlink_ifindex(eth.adapter);
        if (mi == 0)
        {
            log_error(ModuleName, "can't resolve ifindex for member ", eth.adapter, "; not enslaved");
            return;
        }
        int r = netlink_set_master(mi, o.br_ifindex);
        if (r != 0)
        {
            // RX-idling a member the kernel isn't switching would blackhole it
            log_error(ModuleName, "failed to enslave ", eth.adapter, " (", r, "); member stays software-switched");
            return;
        }
        netlink_set_link_up(mi, true);
        eth.set_enslaved(true);
        o.bridge.set_member_offloaded(eth, true);
        o.netdevs ~= eth;
    }

    void cpu_set_promisc(Offload* o)
    {
        if (o.cpu.valid)
            o.cpu.set_promisc(o.bridge.cpu_port_wants_promisc());
    }

    void drain_cpu(Offload* o)
    {
        while (true)
        {
            const(ubyte)[] data;
            uint wire_len;
            MonoTime ts;
            ubyte pkttype;
            ushort vlan_tci;
            ushort vlan_tpid;
            int res = o.cpu.poll_ll(data, wire_len, ts, pkttype, vlan_tci, vlan_tpid);
            if (res <= 0)
                break;

            // Drop our own injected frames the kernel echoes back to the socket.
            if (pkttype == PACKET_OUTGOING)
                continue;
            if (data.length < 14)
                continue;

            // Parse the ethernet header (mirror EthernetInterface.incoming_ethernet_frame
            // but without touching the package-private _offset: hand the L3 payload to
            // init!Ethernet and set the header fields from the wire).
            ref mac_hdr = *cast(const Ethernet*)data.ptr;
            StackPacket packet;
            ref eth = packet.init!Ethernet(data[14 .. $], ts);
            eth.dst = mac_hdr.dst;
            eth.src = mac_hdr.src;
            eth.ether_type = loadBigEndian(&mac_hdr.ether_type);
            if (vlan_tpid != 0)
            {
                if (!packet.set_vlan_tag(vlan_tpid))
                    continue;
                packet.vlan = vlan_tci;
            }

            o.bridge.cpu_port_incoming(&packet.packet);
        }
    }

    // "br-" + the bridge name, capped to IFNAMSIZ-1 (15) chars.
    static const(char)[] make_br_name(const(char)[] name, ref char[15] buf)
    {
        size_t n = 0;
        buf[n++] = 'b';
        buf[n++] = 'r';
        buf[n++] = '-';
        foreach (c; name)
        {
            if (n >= buf.length)
                break;
            buf[n++] = c;
        }
        return buf[0 .. n];
    }
}
