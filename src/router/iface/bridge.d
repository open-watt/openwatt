module router.iface.bridge;

import urt.array;
import urt.log;
import urt.map;
import urt.mem;
import urt.string;
import urt.time;

import manager.collection;
import manager.console;
import manager.features : has;
import manager.plugin;

import router.iface;
import router.iface.address_table;
import router.iface.ethernet;
import router.iface.vlan;
version (bridge_rstp)
    import router.iface.bridge_rstp;
version (bridge_snooping)
    import router.iface.bridge_snooping;
version (wifi_radio)
    import router.iface.wifi : WLANBaseInterface;

nothrow @nogc:


// Kernel-bridge offload seam (docs/LINUX_DATAPLANE.md Phase 3). A platform
// backend (driver.linux.bridge on Linux) installs these so a BridgeInterface
// can drive a kernel bridge without router.iface importing any driver.* module.
// The CPU-port sink injects a frame into the kernel-switched ethernet segment;
// it returns <0 on failure (mirrors BaseInterface.forward's convention).
alias CpuPortSink = int delegate(const(Packet)* packet) nothrow @nogc;
alias PortsChangedHook = void delegate(BridgeInterface bridge) nothrow @nogc;
alias CpuPromiscHook = void delegate(BridgeInterface bridge) nothrow @nogc;
version (bridge_rstp)
    alias PortFlushedHook = void delegate(BaseInterface port) nothrow @nogc;

__gshared PortsChangedHook g_bridge_ports_changed;
__gshared CpuPromiscHook g_bridge_cpu_promisc_changed;
version (bridge_rstp)
    __gshared PortFlushedHook g_bridge_port_flushed;

void register_bridge_offload_hooks(PortsChangedHook ports_changed, CpuPromiscHook promisc_changed)
{
    g_bridge_ports_changed = ports_changed;
    g_bridge_cpu_promisc_changed = promisc_changed;
}


// Bridge switches two domains, split by InterfaceCaps.ethernet:
//  - the ethernet domain: ethernet members, the kernel-offloaded segment via the
//    CPU conduit, and the attachment (frames addressed to the bridge itself)
//  - the exotic domain: exotic members, local delivery, and the attachment
//    (exotic packets crossing the ethernet domain OW-encapsulated)
// The attachment appears in both: it is where the domains meet.
class BridgeInterface : EthernetStation
{
    version (bridge_rstp)
        private alias TreeProperties = AliasSeq!(Prop!("rstp", rstp),
                                                 Prop!("priority", priority),
                                                 Prop!("root-id", root_id, "status"),
                                                 Prop!("root-port", root_port, "status", "d"),
                                                 Prop!("root-path-cost", root_path_cost, "status"));
    else
        private alias TreeProperties = AliasSeq!();

    version (bridge_snooping)
        private alias SnoopingProperties = AliasSeq!(Prop!("igmp-snooping", igmp_snooping),
                                                     Prop!("dhcp-snooping", dhcp_snooping));
    else
        private alias SnoopingProperties = AliasSeq!();

    alias Properties = AliasSeq!(Prop!("vlan-filtering", vlan_filtering),
                                 Prop!("pvid", pvid),
                                 Prop!("ingress-filtering", ingress_filtering),
                                 Prop!("untagged-egress", untagged_egress),
                                 TreeProperties,
                                 SnoopingProperties);
nothrow @nogc:

    enum type_name = "bridge";
    enum path = "/interface/bridge";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!BridgeInterface, id, flags);
        adopt_generated_mac();
        _address_table = AddressTable(32);
        _address_table.insert(mac.ul | (ulong(PacketType.ethernet) << 60), _local_port);
    }

    ~this()
    {
        assert(_tracking_active is null, "Should be clear from shutdown()");

        while (_tracking_free)
        {
            // find batch base by scanning for ptr - 1 in the list
            TagTracking* base = _tracking_free;
            scan: while (true)
            {
                for (TagTracking* p = _tracking_free; p; p = p.next)
                {
                    if (p is base - 1)
                    {
                        --base;
                        continue scan;
                    }
                }
                break;
            }

            // unlink batch
            TagTracking** pp = &_tracking_free;
            while (*pp)
            {
                if (*pp >= base && *pp < base + _tracking_batch_size)
                    *pp = (*pp).next;
                else
                    pp = &(*pp).next;
            }
            free(base[0 .. _tracking_batch_size]);
        }
    }

    // Properties...
    final bool vlan_filtering() const
        => _vlan_filtering;
    final const(char)[] vlan_filtering(bool value)
    {
        immutable previous = _vlan_filtering;
        _vlan_filtering = value;
        ports_changed();
        if (value && any_offloaded)
        {
            _vlan_filtering = previous;
            return hardware_kept_ports;
        }
        mark_set!(typeof(this), "vlan-filtering")();
        return null;
    }

    final ushort pvid() const
        => _bridge_port.pvid;
    final void pvid(typeof(null))
    {
        _bridge_port.pvid = 0;
        mark_set!(typeof(this), "pvid")();
    }
    final const(char)[] pvid(ushort value)
    {
        if (value == 0 || value > 4094)
            return "invalid vlan id";
        _bridge_port.pvid = value;
        mark_set!(typeof(this), "pvid")();
        return null;
    }

    final bool ingress_filtering() const
        => _bridge_port.ingress_filtering;
    final void ingress_filtering(bool value)
    {
        _bridge_port.ingress_filtering = value;
        mark_set!(typeof(this), "ingress-filtering")();
    }

    final bool untagged_egress() const
        => _bridge_port.untagged_egress;
    final void untagged_egress(bool value)
    {
        _bridge_port.untagged_egress = value;
        mark_set!(typeof(this), "untagged-egress")();
    }

    version (bridge_snooping)
    {
        final bool igmp_snooping() const pure
            => _igmp_snooping;
        final void igmp_snooping(bool value)
        {
            _igmp_snooping = value;
            _snoop.clear();
            ports_changed();
            mark_set!(typeof(this), "igmp-snooping")();
        }

        final bool dhcp_snooping() const pure
            => _dhcp_snooping;
        final const(char)[] dhcp_snooping(bool value)
        {
            immutable previous = _dhcp_snooping;
            _dhcp_snooping = value;
            ports_changed();
            if (value && any_offloaded)
            {
                _dhcp_snooping = previous;
                return hardware_kept_ports;
            }
            mark_set!(typeof(this), "dhcp-snooping")();
            return null;
        }
    }

    version (bridge_rstp)
    {
        final bool rstp() const pure
            => _rstp;
        final const(char)[] rstp(bool value)
        {
            if (value != _rstp)
            {
                if (!value)
                    stop_tree();
                _rstp = value;
                ports_changed();
                if (value && any_offloaded)
                {
                    _rstp = false;
                    return hardware_kept_ports;
                }
                if (value && running)
                    start_tree();
            }
            mark_set!(typeof(this), "rstp")();
            return null;
        }

        final ushort priority() const pure
            => _priority;
        final const(char)[] priority(ushort value)
        {
            if (value & 0xFFF)
                return "priority must be a multiple of 4096";
            _priority = value;
            mark_set!(typeof(this), "priority")();
            if (_tree_running)
            {
                _tree.set_identity(mac, _priority, getTime());
                tree_changed();
            }
            return null;
        }

        // The root's priority and address, as 8000.02:00:00:00:00:01
        final const(char)[] root_id() const
        {
            import urt.string.format : tformat;

            immutable ulong id = _root.id;
            if (!id)
                return null;
            return tformat("{0,04x}.{1}", id >> 48, MACAddress(cast(ubyte)(id >> 40), cast(ubyte)(id >> 32), cast(ubyte)(id >> 24), cast(ubyte)(id >> 16), cast(ubyte)(id >> 8), cast(ubyte)id));
        }

        final const(char)[] root_port() const
        {
            foreach (ref m; _members)
                if (&m._tree_port is _root.port)
                    return m.interface_name;
            return null;
        }

        final uint root_path_cost() const pure
            => _root.path_cost;
    }

    // API...

    // --- kernel-bridge offload seam (driver.linux.bridge drives this) ---

    // the kernel would forward these frames without our checks
    final bool software_only() const pure
    {
        version (bridge_rstp)
        {
            if (_rstp)
                return true;
        }
        return filters_traffic;
    }

    // whether a switch chip may forward between this member and the others it may
    final bool chip_forwards(size_t i) const
    {
        version (bridge_rstp)
        {
            if (_rstp && !(_members[i]._tree_number && _members[i]._state == PortState.forwarding))
                return false;
        }
        return running && !filters_traffic;
    }

    version (bridge_rstp)
    {
        // A port that a switch chip has let go of joins the tree, without any change of its link
        final void ports_regrouped()
        {
            _links_stale = true;
            if (!_tree_calling)
                tree_changed();
        }
    }

    final size_t member_count() const
        => _members.length;

    final BaseInterface member_iface(size_t i)
        => _members[i].iface;

    // Mark/unmark a member as kernel-offloaded (by identity, not removal -- the
    // member stays in _members, keeping port indices and the address table stable).
    final void set_member_offloaded(BaseInterface iface, bool offloaded)
    {
        version (bridge_snooping)
            _snoop.clear();     // reports the kernel forwards don't all reach us
        foreach (ref m; _members)
        {
            if (m.iface is iface)
            {
                m.offloaded = offloaded;
                return;
            }
        }
    }

    final void attach_cpu_port(CpuPortSink sink)
    {
        _cpu.send = sink;
        _cpu.active = true;
    }

    final void detach_cpu_port()
    {
        _cpu.active = false;
        _cpu.send = null;
        _address_table.remove_port(_cpu_port, _cpu_port);
    }

    // Ingress from the kernel-switched ethernet segment (the offload module drains
    // the CPU-port socket and feeds frames here). This is a switching ingress like
    // any member port, with src = _cpu_port.
    final void cpu_port_incoming(Packet* packet)
    {
        if (!running || !_cpu.active)
            return packet_free(packet);
        packet = packet_mutable(packet);
        if (!packet)
            return add_rx_drop();

        // Promisc surfaces frames the kernel already switched among its own ports
        // (a sniffer is attached): feed subscribers, nothing else to do.
        ulong dst = destination_address(packet);
        if (!dst.is_multicast_address)
        {
            int dp = _address_table.get(dst);
            if (dp >= 0 && (dp == _cpu_port || (dp < _members.length && _members[dp].offloaded)))
            {
                fire_subscribers(packet);
                return packet_free(packet);
            }
        }

        ulong src = source_address(packet);
        if (!src.is_multicast_address && !is_own_address(src))
            _address_table.insert(src, _cpu_port);

        send(packet, _cpu_port);
    }

    // The CPU port only needs promiscuous mode to feed a sniffer; bridge-addressed
    // and broadcast/multicast frames reach it without it.
    final bool cpu_port_wants_promisc() const
        => _num_subscribers != 0;

    protected override void on_subscribers_changed(bool any)
    {
        if (_cpu.active && g_bridge_cpu_promisc_changed)
            g_bridge_cpu_promisc_changed(this);
    }

    protected override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)*)
    {
        // this is a packet entering the bridge from the bridge interface...

        if (_vlan_filtering)
        {
            if (!classify_vlan(packet, _bridge_port))
                return drop_tx(packet);
        }

        ulong src = source_address(packet);
        if (!src.is_multicast_address)
            _address_table.insert(src, _local_port);

        if (callback)
            return send_tracked(packet, callback);

        size_t length = packet.data.length;
        send(packet, _local_port);
        add_tx_frame(length);
        return 0;
    }

    final override void abort(int msg_handle, MessageState reason = MessageState.aborted)
    {
        debug assert(msg_handle > 0, "Invalid message handle");

        TagTracking* entry = _tracking_active;
        while (entry)
        {
            if (entry.bridge_tag == msg_handle)
            {
                auto cb = entry.upstream_cb;
                entry.upstream_cb = null; // suppress on_port_callback firing upstream during abort
                unlink_tracking(entry);
                foreach (ref pt; entry.port_tags[])
                {
                    if (pt.tag > 0 && pt.iface)
                        pt.iface.abort(pt.tag, reason);
                }
                recycle_tracking(entry);
                if (cb)
                    cb(msg_handle, reason);
                return;
            }
            entry = entry.next;
        }
    }

    final override MessageState msg_state(int msg_handle) const
    {
        const(TagTracking)* entry = _tracking_active;
        while (entry)
        {
            if (entry.bridge_tag == msg_handle)
            {
                if (entry.port_tags.length == 1)
                    return entry.port_tags[0].iface ? entry.port_tags[0].iface.msg_state(entry.port_tags[0].tag) : MessageState.aborted;
                return MessageState.in_flight;
            }
            entry = entry.next;
        }
        return MessageState.complete;
    }

protected:

    override void online()
    {
        super.online();
        update_link_speed();
        version (bridge_rstp)
        {
            if (_rstp)
                start_tree();
        }
    }

    override void offline()
    {
        version (bridge_rstp)
            stop_tree();
        super.offline();
    }

    override void on_slave_link_speed_changed()
    {
        update_link_speed();
        version (bridge_rstp)
        {
            if (_tree_running)
            {
                foreach (ref m; _members)
                    if (m._tree_number && !m._path_cost)
                        configure_tree_port(m);
                tree_changed();
            }
        }
    }

    // a frame leaves by exactly one port, so the fastest member is what the bridge can actually do;
    // members that don't know their rate don't vote
    final void update_link_speed()
    {
        ulong tx = 0, rx = 0;
        foreach (ref m; _members)
        {
            if (!m.iface)
                continue;
            if (m.iface.tx_link_speed > tx)
                tx = m.iface.tx_link_speed;
            if (m.iface.rx_link_speed > rx)
                rx = m.iface.rx_link_speed;
        }
        set_link_speed(tx, rx);
    }

    override CompletionStatus shutdown()
    {
        while (_tracking_active)
            abort(_tracking_active.bridge_tag);
        return super.shutdown();
    }

    override const(char)[] apply_mac(ref MACAddress value)
    {
        ulong type = ulong(PacketType.ethernet) << 60;
        _address_table.remove(mac.ul | type);
        _address_table.insert(value.ul | type, _local_port);
        version (bridge_rstp)
        {
            if (_tree_running)
            {
                _tree.set_identity(value, _priority, getTime());
                tree_changed();
            }
        }
        return null;
    }

    override void update()
    {
        super.update();
        // TODO: AddressTable needs TTL mechanism...
//        _address_table.update();
    }

    final override bool bind_vlan(VLANInterface vlan_interface, bool remove)
    {
        if (!super.bind_vlan(vlan_interface, remove))
            return false;
        ulong key = vlan_interface.mac.ul | (ulong(vlan_interface.vlan) << 48) | (ulong(PacketType.ethernet) << 60);
        if (remove)
            _address_table.remove(key);
        else
            _address_table.insert(key, _local_port);
        return true;
    }

    // The medium is the switched ethernet domain: wrapped frames from the station
    // enter switching at the attachment.
    final override void medium_tx(Packet* packet)
    {
        send(packet, _attach_port);
    }

    // Decapped exotic traffic enters the exotic switching domain at the attachment.
    final override void station_deliver_exotic(Packet* inner)
    {
        ulong src_address = source_address(inner);
        if (!src_address.is_multicast_address)
            _address_table.insert(src_address, _attach_port);

        send(inner, _attach_port);
    }

    final override bool station_owns(ulong address)
    {
        if (cast(PacketType)(address >> 60) == PacketType.ethernet)
            return false;
        int port = _address_table.get(address);
        return port >= 0 && software_domain_port(cast(ubyte)port);
    }

    final override void station_list(PacketType type, scope void delegate(ulong address) nothrow @nogc sink)
    {
        foreach (ulong address, ubyte port; _address_table)
        {
            if (!software_domain_port(port))
                continue;
            PacketType t = cast(PacketType)(address >> 60);
            if (t == PacketType.ethernet)
                continue;
            if (type != PacketType.unknown && t != type)
                continue;
            sink(address);
        }
    }

    final override void slave_incoming(Packet* packet, byte slave_id)
    {
        debug assert(running, "Shouldn't receive packets while not running...?");

        ubyte src_port = cast(ubyte)slave_id;
        // Offloaded members are RX-idled (the kernel switches them), so they must
        // not deliver frames up to the software bridge.
        debug assert(!_members[src_port].offloaded, "offloaded member should be RX-idled");
        BridgePort port = _members[src_port];
        ulong src_address;

        version (bridge_rstp)
        {
            if (port._tree_number)
            {
                if (packet.type == PacketType.ethernet && packet.eth.dst == MACAddress.stp_multicast && packet.vlan_tag == VlanTag.none)
                {
                    // Here the type field holds the length, which leaves out the padding of a short frame
                    immutable size_t length = packet.eth.ether_type;
                    if (length > 1500 || length > packet.data.length)
                        goto drop_packet;
                    _tree.receive(&port._tree_port, cast(const(ubyte)[])packet.data[0 .. length], getTime());
                    tree_changed();
                    return packet_free(packet);
                }
                if (port.state == PortState.discarding)
                    goto drop_packet;
            }
        }

        // Bridges must not forward reserved link-local Ethernet frames.
        if (packet.type == PacketType.ethernet && packet.eth.dst.is_link_local)
            goto drop_packet;

        if (_vlan_filtering)
        {
            if (!classify_vlan(packet, port))
                goto drop_packet;
        }

        version (bridge_snooping)
        {
            if (_dhcp_snooping && !port.trusted && may_be_dhcp_server(packet))
            {
                if (packet.creation_time >= _next_dhcp_warning)
                {
                    log.warning("dropping DHCP server traffic from untrusted port ", port.interface_name);
                    _next_dhcp_warning = packet.creation_time + 10.seconds;
                }
                goto drop_packet;
            }
        }

        src_address = source_address(packet);
        if (!src_address.is_multicast_address && !is_own_address(src_address))
            _address_table.insert(src_address, src_port);

        version (bridge_rstp)
        {
            if (port.state != PortState.forwarding)
                goto drop_packet;
        }

        debug
        {
            if (packet.type == PacketType.ethernet)
            {
                ulong dst_address = destination_address(packet);
                int dst_port = _address_table.get(dst_address);
                if (dst_port >= 0)
                {
                    if (dst_port != src_port && dst_port < _members.length)
                        log.trace("forward: ", packet.eth.src, " -> ", _members[dst_port].iface.name, "(", packet.eth.dst, ") [", packet.data, "]");
                }
                else
                    log.trace("broadcast: ", packet.eth.src, " -> * [", packet.data, "]");
            }
        }
        return send(packet, src_port);

    drop_packet:
        drop(packet);
    }

private:

    void attach_port(BridgePort member)
    {
        foreach (i, m; _members)
            if (m is member)
            {
                member.iface.set_master(ObjectRef!BaseInterface(this), cast(byte)i);
                ports_changed();
                version (bridge_rstp)
                {
                    if (member._tree_number)
                    {
                        configure_tree_port(member);
                        tree_changed();
                    }
                }
                return;
            }
        assert(_members.length < _cpu_port);
        ubyte port = cast(ubyte)_members.length;
        BaseInterface iface = member.iface;
        _members ~= ObjectRef!BridgePort(member);
        iface.set_master(ObjectRef!BaseInterface(this), cast(byte)port);
        static if (has!"modbus")
        {
            // TODO: move this logic into the modbus interface...
            // For modbus member interfaces, we'll pre-populate the MAC table with known device addresses...
            import protocol.modbus;
            import protocol.modbus.iface;
            ModbusInterface mb = dyn_cast!ModbusInterface(iface);
            if (mb)
            {
                ushort vlan = 0;

                auto mod_mb = get_module!ModbusProtocolModule;
                foreach (ref map; mod_mb.remote_servers.values)
                {
                    if (map.iface is iface)
                        _address_table.insert(ulong(map.universal_address) | (ulong(vlan) << 48) | (ulong(PacketType.modbus) << 60), port);
                }
            }
        }

        ports_changed();
        version (bridge_rstp)
        {
            if (_tree_running)
            {
                add_tree_port(member);
                tree_changed();
            }
        }
        if (running && (iface.caps & InterfaceCaps.ethernet))
            station_link_up();
    }

    void detach_port(BridgePort member)
    {
        foreach (i, m; _members)
        {
            if (m !is member)
                continue;
            version (bridge_rstp)
                remove_tree_port(member);
            _members.remove(i);
            _address_table.remove_port(cast(ubyte)i, _cpu_port);
            version (bridge_snooping)
            {
                // the first port past the limit has just come within it, with its listeners unknown
                if (_members.length >= _snoop.max_ports)
                    _snoop.clear();
                else
                    _snoop.remove_port(cast(ubyte)i);
            }
            foreach (j; i .. _members.length)
                if (auto iface = _members[j].iface)
                    iface.set_master(ObjectRef!BaseInterface(this), cast(byte)j);
            cancel_port(member.iface);
            ports_changed();
            version (bridge_rstp)
            {
                if (_tree_running)
                    tree_changed();
            }
            return;
        }
    }

    version (bridge_rstp)
    {
        void start_tree()
        {
            _tree.on_send = &send_bpdu;
            _tree.on_state = &tree_state_changed;
            _tree.on_flush = &flush_tree_port;
            _tree.set_identity(mac, _priority, getTime());
            _tree_running = true;
            foreach (ref m; _members)
                add_tree_port(m);
            tree_changed();
        }

        void stop_tree()
        {
            if (!_tree_running)
                return;
            foreach (ref m; _members)
                remove_tree_port(m);
            _tree_running = false;
            tree_changed();
        }

        // Only ethernet members can hear other bridges
        void add_tree_port(BridgePort port)
        {
            BaseInterface iface = port.iface;
            if (!iface || !(iface.caps & InterfaceCaps.ethernet))
                return;
            ubyte number = 1;
            for (size_t i = 0; i < _members.length;)
            {
                if (_members[i]._tree_number == number)
                {
                    ++number;
                    i = 0;
                }
                else
                    ++i;
            }
            port._tree_number = number;
            port.set_state(PortState.discarding);
            immutable MonoTime now = getTime();
            PortConfig config = port.tree_config;
            _tree.add(&port._tree_port, number, config, now);
            iface.subscribe(&member_state_changed);
            _tree.link_changed(&port._tree_port, port.tree_link, now);
        }

        void remove_tree_port(BridgePort port)
        {
            if (!port._tree_number)
                return;
            if (auto iface = port.iface)
                iface.unsubscribe(&member_state_changed);
            _tree.remove(&port._tree_port, getTime());
            port._tree_number = 0;
            port.set_state(PortState.forwarding);
            port.set_role(PortRole.disabled);
        }

        void configure_tree_port(BridgePort port)
        {
            PortConfig config = port.tree_config;
            _tree.configure(&port._tree_port, config, getTime());
        }

        void member_state_changed(ActiveObject object, StateSignal signal)
        {
            if (signal == StateSignal.destroyed)
                return;
            foreach (ref m; _members)
            {
                if (m.iface !is object)
                    continue;
                _tree.link_changed(&m._tree_port, m.tree_link, getTime());
                return tree_changed();
            }
        }

        void send_bpdu(TreePort* port, const(ubyte)[] bpdu)
        {
            // A switch that failed to block a port still forwards through it until it restarts, so agree to nothing
            static if (has!"eth_switch")
            {
                foreach (ref m; _members)
                {
                    if (m.hw_domain && m._state != PortState.forwarding)
                        return;
                }
            }
            foreach (ref m; _members)
            {
                if (&m._tree_port !is port)
                    continue;
                StackPacket packet;
                ref eth = packet.init!Ethernet(bpdu);
                eth.dst = MACAddress.stp_multicast;
                eth.src = mac;
                eth.ether_type = cast(ushort)bpdu.length;
                m.iface.forward(&packet.packet);
                return;
            }
        }

        void tree_state_changed(TreePort* port, PortState state)
        {
            bool opened = state == PortState.forwarding;
            foreach (ref m; _members)
            {
                if (&m._tree_port !is port)
                    continue;
                bool was_open = m._state == PortState.forwarding;
                m.set_state(state);
                if (opened != was_open && g_bridge_ports_changed)
                {
                    _tree_calling = true;
                    g_bridge_ports_changed(this);
                    _tree_calling = false;
                }
            }
            _tree_opened |= opened;
        }

        void flush_tree_port(TreePort* port)
        {
            foreach (i, ref m; _members)
            {
                if (&m._tree_port !is port)
                    continue;
                _address_table.remove_port(cast(ubyte)i, cast(ubyte)i);
                version (bridge_snooping)
                    _snoop.clear();
                if (m.hw_domain && g_bridge_port_flushed)
                    g_bridge_port_flushed(m.iface);
                return;
            }
        }

        void run_tree(MonoTime now)
        {
            _tree_deadline = MonoTime.init;
            _tree.update(now);
            tree_changed();
        }

        void tree_timer(MonoTime)
            => run_tree(getTime());

        // Follows every call into the tree
        void tree_changed()
        {
            while (_links_stale)
            {
                _links_stale = false;
                foreach (ref m; _members)
                {
                    if (m._tree_number)
                        _tree.link_changed(&m._tree_port, m.tree_link, getTime());
                }
            }

            foreach (ref m; _members)
                if (m._tree_number)
                    m.set_role(m._tree_port.role);
            TreeRoot root;
            if (_tree_running)
                root = TreeRoot(_tree.root_id, _tree.root_port, _tree.root_path_cost);
            if (root != _root)
            {
                _root = root;
                mark_set!(typeof(this), [ "root-id", "root-port", "root-path-cost" ])();
            }

            // the other stations couldn't hear us while the port discarded
            if (_tree_opened)
            {
                _tree_opened = false;
                station_link_up();
            }

            immutable MonoTime next = _tree_running ? _tree.deadline : MonoTime.init;
            if (next == _tree_deadline)
                return;
            version (unittest)
                if (!g_app)
                    return;
            if (_tree_deadline)
                g_app.cancel(&tree_timer);
            _tree_deadline = next;
            if (next)
                g_app.schedule(next, &tree_timer);
        }
    }

    void cancel_port(BaseInterface iface)
    {
        for (TagTracking* entry = _tracking_active; entry;)
        {
            bool affected;
            foreach (ref pt; entry.port_tags[])
                affected |= pt.iface is iface;
            if (affected)
            {
                abort(entry.bridge_tag);
                entry = _tracking_active;
            }
            else
                entry = entry.next;
        }
    }

    enum hardware_kept_ports = "the kernel or a switch chip still switches the bridge's ports";

    bool filters_traffic() const pure
    {
        version (bridge_snooping)
        {
            if (_dhcp_snooping)
                return true;
        }
        return _vlan_filtering;
    }

    bool any_offloaded()
    {
        version (linux)
            enum can_offload = true;
        else
            enum can_offload = has!"eth_switch";
        static if (can_offload)
        {
            foreach (ref m; _members)
            {
                if (m.offloaded || m.hw_domain)
                    return true;
            }
        }
        return false;
    }

    void ports_changed()
    {
        if (running)
        {
            update_link_speed();
            if (g_bridge_ports_changed)
                g_bridge_ports_changed(this);
        }
    }

    enum ubyte _local_port  = 0xFE;
    enum ubyte _attach_port = 0xFD; // the station (EthernetStation): where the exotic and ethernet domains meet
    enum ubyte _cpu_port    = 0xFC; // kernel-offloaded ethernet segment, reached via the CPU-port AF_PACKET on br-<name>
    enum _tracking_batch_size = 4;

    struct CpuPort
    {
        CpuPortSink send;
        bool active;
    }
    CpuPort _cpu;

    struct PortTag
    {
        ObjectRef!BaseInterface iface;
        int tag;
    }

    struct TagTracking
    {
        nothrow @nogc:
        TagTracking* next;
        BridgeInterface bridge;
        MessageCallback upstream_cb;
        Array!PortTag port_tags;
        ubyte bridge_tag;
        ubyte pending;
        bool any_succeeded;

        void on_port_callback(int port_tag, MessageState state) nothrow @nogc
        {
            if (port_tag <= 0)
                return;

            // handle unicast with higher fidelity
            if (port_tags.length == 1)
            {
                if (upstream_cb)
                {
                    auto cb = upstream_cb;
                    int tag = bridge_tag;
                    if (state >= MessageState.complete)
                    {
                        bridge.unlink_tracking(&this);
                        bridge.recycle_tracking(&this);
                    }
                    cb(tag, state);
                }
                return;
            }

            if (state < MessageState.complete)
                return;
            if (state == MessageState.complete)
                any_succeeded = true;

            if (--pending == 0)
            {
                if (upstream_cb)
                {
                    auto cb = upstream_cb;
                    int tag = bridge_tag;
                    auto result = any_succeeded ? MessageState.complete : MessageState.failed;
                    bridge.unlink_tracking(&this);
                    bridge.recycle_tracking(&this);
                    cb(tag, result);
                }
                return;
            }

            foreach (ref pt; port_tags[])
            {
                if (pt.tag != port_tag)
                    continue;
                pt.tag = 0;
                break;
            }
        }
    }

    bool _vlan_filtering;
    BridgePortConfig _bridge_port = BridgePortConfig(1, false, true);
    Array!(ObjectRef!BridgePort) _members;
    AddressTable _address_table;
    version (bridge_rstp)
    {
        bool _rstp;
        bool _tree_running;
        bool _tree_opened;
        bool _tree_calling; // the tree waits for us, and can't be called until we return
        bool _links_stale;
        ushort _priority = default_bridge_priority;
        SpanningTree _tree;
        MonoTime _tree_deadline;
        TreeRoot _root;

        struct TreeRoot
        {
            ulong id;
            const(TreePort)* port;
            uint path_cost;
        }
    }
    version (bridge_snooping)
    {
        bool _igmp_snooping;
        bool _dhcp_snooping;
        MonoTime _next_dhcp_warning;
        MulticastSnoop _snoop;
    }

    TagTracking* _tracking_free;
    TagTracking* _tracking_active;
    TagAllocator _bridge_tags;

    bool classify_vlan(Port)(Packet* packet, auto ref const Port port)
    {
        if (packet.has_inline_vlan_tag && !packet.promote_vlan_tag())
            return false;

        bool tagged = packet.vlan_tag != VlanTag.none;
        ushort vid = packet.vid;
        if (!tagged && vid != 0)
            return true;
        if (!tagged || vid == 0)
        {
            if (port.pvid == 0)
                return false;
            packet.vlan = (packet.vlan & 0xF000) | port.pvid;
            return true;
        }
        if (vid != port.pvid && port.ingress_filtering)
            return false;
        return true;
    }

    bool prepare_egress(Port)(Packet* packet, auto ref const Port port)
    {
        if (packet.vid != port.pvid)
            return false;
        if (port.untagged_egress)
            packet.consume_vlan_tag();
        else if (packet.type == PacketType.ethernet && packet.vlan_tag == VlanTag.none)
            packet.vlan_tag = VlanTag._8100;
        return true;
    }

    ulong source_address(const(Packet)* packet)
    {
        ulong address = get_network_src_address(packet);
        return _vlan_filtering || packet.vlan_tag == VlanTag.none ? address : address & ~network_address_vid_mask;
    }

    // A port can reflect our own frames. Learning our address there would drop everything sent to us through that port.
    // Another station may have the same address on a VLAN where we have none.
    bool is_own_address(ulong address)
    {
        ulong key(MACAddress station, ushort vlan)
            => station.ul | (_vlan_filtering ? ulong(vlan) << 48 : 0) | (ulong(PacketType.ethernet) << 60);

        if (address == key(mac, _bridge_port.pvid))
            return true;
        foreach (vif; _vlans[])
            if (address == key(vif.mac, vif.vlan))
                return true;
        return false;
    }

    ulong destination_address(const(Packet)* packet)
    {
        ulong address = get_network_dst_address(packet);
        return _vlan_filtering || packet.vlan_tag == VlanTag.none ? address : address & ~network_address_vid_mask;
    }

    // an exotic address is ours if it lives behind a software-domain port (a local
    // endpoint or an exotic member), not across the ethernet domain
    bool software_domain_port(ubyte port)
    {
        if (port == _attach_port || port == _cpu_port)
            return false;
        if (port == _local_port)
            return true;
        return port < _members.length && _members[port].iface && !(_members[port].iface.caps & InterfaceCaps.ethernet);
    }

    void local_dispatch(Packet* packet)
    {
        if (!_vlan_filtering)
        {
            incoming_packet(packet);
            return;
        }

        ushort vlan = packet.vlan & 0x0FFF;
        if (vlan == _bridge_port.pvid)
        {
            if (_bridge_port.untagged_egress)
                packet.consume_vlan_tag();
            incoming_packet(packet);
            return;
        }
        // walk inherited _vlans Array for the matching sub-iface
        foreach (vif; _vlans[])
        {
            if (vif.vlan == vlan && (packet.vlan_tag == VlanTag.none || vif.tag == packet.vlan_tag))
            {
                vif.vlan_incoming(packet);
                return;
            }
        }
        packet_free(packet);    // not a member of this vlan
    }

    ulong flood_ports(const(Packet)* packet, ubyte src_port, ulong address)
    {
        version (bridge_snooping)
        {
            if (_igmp_snooping && packet.type == PacketType.ethernet && address.is_multicast_address)
                return _snoop.flood_ports(packet, src_port, address);
        }
        return ulong.max;
    }

    static bool floods_to(ulong ports, size_t port) pure
        => port >= 64 || (ports >> port) & 1;

    void send(Packet* packet, ubyte src_port) nothrow @nogc
    {
        if (!running)
            return packet_free(packet);

        bool is_eth = packet.type == PacketType.ethernet;
        static if (has!"eth_switch")
            ubyte src_domain = src_port < _members.length ? _members[src_port].hw_domain : 0;
        else
            enum ubyte src_domain = 0;

        ulong address = destination_address(packet);
        if (!address.is_multicast_address)
        {
            int dst_port = _address_table.get(address);
            if (dst_port >= 0)
            {
                if (dst_port == src_port)
                    return packet_free(packet);

                if (dst_port == _local_port)
                    return local_dispatch(packet);
                else if (dst_port == _attach_port)
                {
                    // exotic packet crossing to the ethernet domain
                    if (!is_eth)
                    {
                        if (station_egress(packet, true))
                            return;
                        add_tx_drop();
                    }
                }
                else if (dst_port == _cpu_port)
                {
                    // host across the kernel-switched segment; inject via the CPU port
                    if (_cpu.active && is_eth)
                        _cpu.send(packet);
                }
                else if (_members[dst_port].offloaded)
                {
                    // kernel switches the ethernet segment; inject via the CPU port
                    if (_cpu.active && src_port != _cpu_port)
                        _cpu.send(packet);
                }
                else if (_members[dst_port].passes_traffic && !(src_domain && _members[dst_port].hw_domain == src_domain))
                {
                    if (_vlan_filtering && !prepare_egress(packet, _members[dst_port]))
                        return packet_free(packet);
                    if (_members[dst_port].iface.forward(packet) < 0)
                        add_tx_drop();
                    return;
                }
                return packet_free(packet);
            }
        }

        // broadcast, or unknown destination: flood within the packet's switching domain
        ulong ports = flood_ports(packet, src_port, address);
        foreach (i, ref member; _members)
        {
            if (i == src_port || !floods_to(ports, i) || member.offloaded || !member.passes_traffic || (src_domain && member.hw_domain == src_domain))
                continue;
            bool eth_member = (member.iface.caps & InterfaceCaps.ethernet) != 0;
            if (eth_member != is_eth)
                continue;

            StackPacket outgoing;
            outgoing.init_view(packet);
            if (_vlan_filtering)
            {
                if (!prepare_egress(&outgoing.packet, member))
                    continue;
            }

            if (member.iface.forward(&outgoing.packet) < 0)
                add_tx_drop();
        }

        if (is_eth)
        {
            // flood once into the kernel-switched ethernet segment (split-horizon: not
            // when the frame came from there). The kernel floods among the netdev members.
            if (_cpu.active && src_port != _cpu_port)
                _cpu.send(packet);
            if (src_port != _local_port && src_port != _attach_port)
                return local_dispatch(packet);
        }
        else
        {
            // exotic floods cross the attachment once; the wrapped frame floods the ethernet domain
            if (src_port != _attach_port)
                station_egress(packet);
            if (src_port != _local_port)
                return local_dispatch(packet);
        }
        packet_free(packet);
    }

    TagTracking* alloc_tracking()
    {
        if (_tracking_free)
        {
            TagTracking* entry = _tracking_free;
            _tracking_free = entry.next;
            entry.next = null;
            return entry;
        }

        // batch-allocate
        TagTracking[] batch = alloc_array!TagTracking(_tracking_batch_size);
        assert(batch.ptr, "Out of memory");
        foreach (i; 0 .. _tracking_batch_size)
        {
            if (i == 0)
                continue;
            batch[i].next = _tracking_free;
            _tracking_free = &batch[i];
        }
        return &batch[0];
    }

    void unlink_tracking(TagTracking* entry)
    {
        TagTracking** pp = &_tracking_active;
        while (*pp)
        {
            if (*pp is entry)
            {
                *pp = entry.next;
                break;
            }
            pp = &(*pp).next;
        }
    }

    void recycle_tracking(TagTracking* entry)
    {
        _bridge_tags.free(entry.bridge_tag);
        entry.upstream_cb = null;
        entry.port_tags.clear();
        entry.bridge_tag = 0;
        entry.pending = 0;
        entry.any_succeeded = false;
        entry.next = _tracking_free;
        _tracking_free = entry;
    }

    void link_active(TagTracking* entry)
    {
        entry.bridge = this;
        entry.next = _tracking_active;
        _tracking_active = entry;
    }

    int send_tracked(Packet* packet, MessageCallback callback)
    {
        scope (exit) packet_free(packet);
        if (!running)
            return -1;

        bool is_eth = packet.type == PacketType.ethernet;
        size_t length = packet.data.length;

        TagTracking* tracking = alloc_tracking();
        bool any_succeeded = false;
        ulong ports;

        ulong address = destination_address(packet);
        if (!address.is_multicast_address)
        {
            int dst_port = _address_table.get(address);
            if (dst_port >= 0)
            {
                if (dst_port == _local_port)
                {
                    recycle_tracking(tracking);
                    local_dispatch(packet);
                    packet = null;
                    return 0;
                }

                if (dst_port == _attach_port)
                {
                    // crossing to the ethernet domain is synchronous
                    recycle_tracking(tracking);
                    if (is_eth || !station_egress(packet))
                        return -1;
                    add_tx_frame(length);
                    return 0;
                }

                if (dst_port == _cpu_port || _members[dst_port].offloaded)
                {
                    // kernel switches the ethernet segment; inject via the CPU port
                    // (fire-and-forget -- AF_PACKET sendto has no ack to track).
                    recycle_tracking(tracking);
                    if (_cpu.active)
                        _cpu.send(packet);
                    add_tx_frame(length);
                    return 0;
                }

                // unicast to known port
                if (!_members[dst_port].passes_traffic)
                {
                    recycle_tracking(tracking);
                    return -1;
                }

                if (_vlan_filtering && !prepare_egress(packet, _members[dst_port]))
                {
                    recycle_tracking(tracking);
                    return -1;
                }

                int tag = _members[dst_port].iface.forward(packet, &tracking.on_port_callback);
                packet = null;
                if (tag <= 0)
                {
                    recycle_tracking(tracking);

                    if (tag == 0)
                        add_tx_frame(length);
                    return tag;
                }
                tracking.port_tags.pushBack(PortTag(ObjectRef!BaseInterface(_members[dst_port].iface), tag));
                tracking.pending = 1;
                goto finalize;
            }
        }

        // broadcast / unknown destination: flood within the packet's switching domain
        ports = flood_ports(packet, _local_port, address);
        foreach (i, ref member; _members)
        {
            bool eth_member = (member.iface.caps & InterfaceCaps.ethernet) != 0;
            if (!floods_to(ports, i) || !member.passes_traffic || member.offloaded || eth_member != is_eth)
                continue;

            StackPacket outgoing;
            outgoing.init_view(packet);
            if (_vlan_filtering && !prepare_egress(&outgoing.packet, member))
                continue;

            int tag = member.iface.forward(&outgoing.packet, &tracking.on_port_callback);
            if (tag > 0)
            {
                tracking.port_tags.pushBack(PortTag(ObjectRef!BaseInterface(member.iface), tag));
                ++tracking.pending;
            }
            else if (tag == 0)
                any_succeeded = true;
        }

        if (is_eth)
        {
            // flood into the kernel-switched ethernet segment (send_tracked is only
            // called for the bridge's own egress, so src is never the CPU port).
            if (_cpu.active)
            {
                _cpu.send(packet);
                any_succeeded = true;
            }
        }
        else
        {
            // exotic floods cross the attachment; the wrapped frame floods the ethernet domain
            if (station_egress(packet))
                any_succeeded = true;
        }

        if (tracking.pending == 0)
        {
            recycle_tracking(tracking);

            if (any_succeeded)
                add_tx_frame(length);
            return any_succeeded ? 0 : -1;
        }

        tracking.any_succeeded = any_succeeded;

    finalize:
        int btag = _bridge_tags.alloc();
        if (btag < 0)
        {
            foreach (ref pt; tracking.port_tags[])
                if (pt.iface)
                    pt.iface.abort(pt.tag);
            recycle_tracking(tracking);
            return -1;
        }
        tracking.bridge_tag = cast(ubyte)btag;
        tracking.upstream_cb = callback;
        link_active(tracking);

        add_tx_frame(length);
        return btag;
    }
}


private struct BridgePortConfig
{
    ushort pvid = 1;
    bool ingress_filtering = true;
    bool untagged_egress = true;
}

// Any wired link down to 20 Mbps is preferred. A radio's rate never settles, and each change would rebuild the tree.
version (bridge_rstp)
private enum uint default_wifi_path_cost = 1_000_000;

version (bridge_rstp)
enum PortChoice : ubyte
{
    detect,
    no,
    yes,
}

final class BridgePort : BaseObject
{
    version (bridge_rstp)
        private alias TreeProperties = AliasSeq!(Prop!("path-cost", path_cost),
                                                 Prop!("priority", priority),
                                                 Prop!("edge", edge),
                                                 Prop!("point-to-point", point_to_point),
                                                 Prop!("role", role, "status", "d"),
                                                 Prop!("state", state, "status", "d"));
    else
        private alias TreeProperties = AliasSeq!();

    version (bridge_snooping)
        private alias SnoopingProperties = AliasSeq!(Prop!("trusted", trusted));
    else
        private alias SnoopingProperties = AliasSeq!();

    alias Properties = AliasSeq!(Prop!("bridge", bridge),
                                 Prop!("interface", interface_name),
                                 Prop!("pvid", pvid),
                                 Prop!("ingress-filtering", ingress_filtering),
                                 Prop!("untagged-egress", untagged_egress),
                                 TreeProperties,
                                 SnoopingProperties);
nothrow @nogc:

    ~this() {}

    alias ChangedHandler = void delegate(BridgePort) nothrow @nogc;

    void subscribe(ChangedHandler handler)
    {
        _subscribers ~= handler;
    }

    void unsubscribe(ChangedHandler handler)
    {
        _subscribers.removeFirst(handler);
    }

    override bool disabled() const pure
        => super.disabled;

    override void disabled(bool value)
    {
        super.disabled(value);
        changed();
    }

    enum type_name = "bridge-port";
    enum path = "/interface/bridge/port";
    enum collection_id = CollectionType.bridge_port;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!BridgePort, id, flags);
    }

    final const(char)[] bridge() const pure
        => _bridge.name[];

    override ObjectFlags flags() const
    {
        ObjectFlags value = super.flags;
        if ((_bridge && (_bridge.flags & ObjectFlags.dynamic)) || (_iface && (_iface.flags & ObjectFlags.dynamic)))
            value |= ObjectFlags.dynamic;
        return value;
    }

    final const(char)[] bridge(const(char)[] value)
    {
        if (auto obj = Collection!BaseInterface().get(value))
            if (!dyn_cast!BridgeInterface(obj))
                return "master must be a bridge";
        if (auto error = check_membership(value, interface_name))
            return error;
        unbind();
        _bridge = ObjectRef!BridgeInterface(value);
        mark_set!(typeof(this), [ "bridge", "flags" ])();
        changed();
        return null;
    }

    final const(char)[] interface_name() const pure
        => _iface.name[];

    final const(char)[] interface_name(const(char)[] value)
    {
        auto obj = Collection!BaseInterface().get(value);
        if (obj && (obj.flags & ObjectFlags.temporary))
            return "temporary interfaces cannot be bridge ports";
        if (auto error = check_membership(bridge, value))
            return error;
        static if (has!"lag")
            if (obj && obj !is _iface.get && (obj.flags & ObjectFlags.slave))
                return "interface already has a master";
        unbind();
        _iface = ObjectRef!BaseInterface(value);
        mark_set!(typeof(this), [ "interface", "flags" ])();
        changed();
        return null;
    }

    final ushort pvid() const pure
        => _config.pvid;

    final const(char)[] pvid(ushort value)
    {
        if (value == 0 || value > 4094)
            return "invalid vlan id";
        _config.pvid = value;
        mark_set!(typeof(this), "pvid")();
        changed();
        return null;
    }

    final bool ingress_filtering() const pure
        => _config.ingress_filtering;

    final void ingress_filtering(bool value)
    {
        _config.ingress_filtering = value;
        mark_set!(typeof(this), "ingress-filtering")();
        changed();
    }

    final bool untagged_egress() const pure
        => _config.untagged_egress;

    final void untagged_egress(bool value)
    {
        _config.untagged_egress = value;
        mark_set!(typeof(this), "untagged-egress")();
        changed();
    }

    version (bridge_rstp)
    {
        // 0 follows the link speed
        final uint path_cost() const pure
            => _path_cost;
        final const(char)[] path_cost(uint value)
        {
            if (value > 200_000_000)
                return "path cost must be at most 200000000";
            _path_cost = value;
            mark_set!(typeof(this), "path-cost")();
            changed();
            return null;
        }

        final ubyte priority() const pure
            => _priority;
        final const(char)[] priority(ubyte value)
        {
            if (value & 0xF)
                return "priority must be a multiple of 16";
            _priority = value;
            mark_set!(typeof(this), "priority")();
            changed();
            return null;
        }

        final PortChoice edge() const pure
            => _edge;
        final void edge(PortChoice value)
        {
            _edge = value;
            mark_set!(typeof(this), "edge")();
            changed();
        }

        final PortChoice point_to_point() const pure
            => _point_to_point;
        final void point_to_point(PortChoice value)
        {
            _point_to_point = value;
            mark_set!(typeof(this), "point-to-point")();
            changed();
        }

        final PortRole role() const pure
            => _role;

        final PortState state() const pure
            => _state;
    }

    version (bridge_snooping)
    {
        bool trusted() const pure
            => _trusted;
        void trusted(bool value)
        {
            _trusted = value;
            mark_set!(typeof(this), "trusted")();
        }
    }

protected:
    override bool validate() const
        => bridge.length && interface_name.length;

private:
    Array!ChangedHandler _subscribers;
    ObjectRef!BridgeInterface _bridge;
    ObjectRef!BaseInterface _iface;
    BridgePortConfig _config;
    bool offloaded;
    version (bridge_rstp)
    {
        ubyte _tree_number;     // 0 when the tree doesn't include this port
        ubyte _priority = default_port_priority;
        PortChoice _edge;
        PortChoice _point_to_point;
        PortRole _role;
        PortState _state = PortState.forwarding;
        uint _path_cost;
        TreePort _tree_port;
    }
    version (bridge_snooping)
        bool _trusted;

    BaseInterface iface()
        => _iface;

    static if (has!"eth_switch")
    {
        ubyte hw_domain()
            => _iface ? _iface.hw_domain : 0;
    }
    else
        enum ubyte hw_domain = 0;

    bool passes_traffic()
    {
        version (bridge_rstp)
        {
            if (_state != PortState.forwarding)
                return false;
        }
        return _iface.running;
    }

    version (bridge_rstp)
    {
        // A chip that hasn't let go may forward past us.
        bool tree_link()
            => _iface && _iface.running && _iface.link_up && !(hw_domain && _state != PortState.forwarding);

        PortConfig tree_config()
        {
            PortConfig config;
            bool is_ap;
            uint wifi_cost;
            version (wifi_radio)
            {
                if (auto wlan = dyn_cast!WLANBaseInterface(_iface.get))
                {
                    is_ap = wlan.is_ap;
                    wifi_cost = default_wifi_path_cost;
                }
            }
            if (_path_cost)
                config.path_cost = _path_cost;
            else if (wifi_cost)
                config.path_cost = wifi_cost;
            else if (ulong speed = _iface.tx_link_speed)
                config.path_cost = default_path_cost(speed);
            config.priority = _priority;
            // Most access points only serve hosts. One with bridges behind it has them share its air.
            config.edge = _edge == PortChoice.yes || (is_ap && _edge == PortChoice.detect);
            config.auto_edge = _edge == PortChoice.detect;
            config.point_to_point = _point_to_point == PortChoice.yes || (!is_ap && _point_to_point == PortChoice.detect);
            return config;
        }

        void set_state(PortState value)
        {
            if (value == _state)
                return;
            _state = value;
            mark_set!(typeof(this), "state")();
        }

        void set_role(PortRole value)
        {
            if (value == _role)
                return;
            _role = value;
            mark_set!(typeof(this), "role")();
        }
    }

    BridgeInterface bridge_object()
        => _bridge.get;

    const(char)[] check_membership(const(char)[] master, const(char)[] member)
    {
        if (!member.length)
            return null;
        foreach (p; Collection!BridgePort().values)
            if (p !is this && p.interface_name == member)
                return "interface already has a bridge port";
        const(char)[] ancestor = master;
        for (uint depth = 0; ancestor.length; ++depth)
        {
            if (ancestor == member || depth > Collection!BridgePort().item_count)
                return "bridge membership would form a cycle";
            const(char)[] next;
            foreach (p; Collection!BridgePort().values)
                if (p !is this && p.interface_name == ancestor)
                {
                    next = p.bridge;
                    break;
                }
            ancestor = next;
        }
        uint count;
        foreach (p; Collection!BridgePort().values)
            if (p !is this && p.bridge == master)
                ++count;
        return count >= BridgeInterface._cpu_port ? "too many bridge ports" : null;
    }

    void unbind()
    {
        if (auto b = bridge_object())
            b.detach_port(this);
        if (_iface && _iface._master.name[] == bridge)
            _iface.set_master(ObjectRef!BaseInterface.init, 0);
        offloaded = false;
    }

    void endpoint_created()
    {
        mark_set!(typeof(this), "flags")();
        changed();
    }

    void changed()
    {
        for (size_t i = 0; i < _subscribers.length;)
        {
            auto handler = _subscribers[i];
            handler(this);
            if (i < _subscribers.length && _subscribers[i] is handler)
                ++i;
        }
    }

    void reconcile()
    {
        if (disabled || !validate())
        {
            unbind();
            return;
        }
        if (!_iface)
            return;
        static if (has!"lag")
            if ((_iface.flags & ObjectFlags.slave) && _iface._master.get !is bridge_object())
                return log.warning("interface already has a master");
        if (auto b = bridge_object())
            b.attach_port(this);
        else
            _iface.set_master(ObjectRef!BaseInterface(bridge), 0);
    }
}

struct BridgeInterfaceModule
{
    mixin DeclareStaticModule!"interface.bridge";
    static __gshared BridgeInterfaceModule module_state;
nothrow @nogc:

    void init()
    {
        g_app.console.register_collection!BridgeInterface();
        g_app.console.register_collection!BridgePort();
        version (bridge_rstp)
        {
            g_app.register_enum!PortChoice();
            g_app.register_enum!PortRole();
            g_app.register_enum!PortState();
        }
        version (bridge_snooping)
            g_app.console.register_command!(mdb_print, "print")("/interface/bridge/mdb", &this);
        Collection!BridgePort().subscribe(&ports_changed);
        register_object_lifecycle_handler(&endpoint_changed);
    }

    void update()
    {
        Collection!BridgePort().update_all();
    }

    void deinit()
    {
        foreach (port; Collection!BridgePort().values)
            port.unsubscribe(&port_changed);
        Collection!BridgePort().unsubscribe(&ports_changed);
        unregister_object_lifecycle_handler(&endpoint_changed);
    }

    version (bridge_snooping)
    CommandState mdb_print(Session session)
    {
        import manager.console.table;
        import urt.mem.temp : tconcat;

        Table t;
        t.add_column("bridge");
        t.add_column("group");
        t.add_column("vid", Table.TextAlign.right);
        t.add_column("port");
        t.add_column("expires", Table.TextAlign.right);

        MonoTime now = getTime();
        foreach (bridge; Collection!BridgeInterface().values)
        {
            foreach (ref g; bridge._snoop.groups)
            {
                if (!g.address.is_multicast_address)
                    continue;
                ushort vid = (g.address & network_address_vid_mask) >> 48;
                foreach (ref m; g.members)
                {
                    if (now >= m.expiry)
                        continue;
                    t.add_row();
                    t.cell(bridge.name[]);
                    t.cell(tconcat(MACAddress.from_ul(g.address)));
                    t.cell(vid ? tconcat(vid) : "");
                    t.cell(bridge._members[m.port].interface_name);
                    t.cell(tconcat((m.expiry - now).as!"seconds", "s"));
                }
            }
        }
        return print_table(session, t);
    }

private:
    void ports_changed(BaseObject obj, CollectionEvent event)
    {
        auto port = dyn_cast!BridgePort(obj);
        if (event == CollectionEvent.removed)
        {
            port.unsubscribe(&port_changed);
            port.unbind();
        }
        else
        {
            port.subscribe(&port_changed);
            port.reconcile();
        }
    }

    void port_changed(BridgePort port)
    {
        port.reconcile();
    }

    void endpoint_changed(BaseObject obj, ObjectLifecycleEvent event)
    {
        auto iface = dyn_cast!BaseInterface(obj);
        if (!iface)
            return;
        foreach (port; Collection!BridgePort().values)
        {
            if (port._iface !is iface && cast(BaseInterface)port._bridge.get !is iface)
                continue;
            if (event == ObjectLifecycleEvent.created)
                port.endpoint_created();
            else if (iface.flags & ObjectFlags.dynamic)
                port.destroy();
            else
            {
                if (auto b = port.bridge_object())
                    b.detach_port(port);
                port.offloaded = false;
            }
        }
    }
}

unittest
{
    final class TestPort : BaseInterface
    {
        enum type_name = "bridge-test-port";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!TestPort, id, flags);
            _caps |= InterfaceCaps.ethernet;
        }

        void start()
        {
            if (!running)
                set_state(State.validate);
            set_state(State.starting);
        }

        void receive(Packet* packet)
        {
            incoming_packet(packet);
        }

        override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)*)
        {
            packet_free(packet);
            ++sends;
            pending = callback;
            return callback ? 17 : 0;
        }

        override void abort(int, MessageState reason)
        {
            auto callback = pending;
            pending = null;
            if (callback)
                callback(17, reason);
        }

        MessageCallback pending;
        uint sends;
    }

    auto module_ = alloc!BridgeInterfaceModule();
    Collection!BridgePort().subscribe(&module_.ports_changed);
    register_object_lifecycle_handler(&module_.endpoint_changed);
    scope(exit)
    {
        Collection!BridgePort().unsubscribe(&module_.ports_changed);
        unregister_object_lifecycle_handler(&module_.endpoint_changed);
        free(module_);
    }

    struct Observer
    {
        uint first_calls, second_calls, third_calls;
        uint row_calls;
    nothrow @nogc:
        void row_changed(BridgePort)
        {
            ++row_calls;
        }

        void first(BaseObject, CollectionEvent event)
        {
            ++first_calls;
            if (event == CollectionEvent.added)
            {
                Collection!BridgePort().unsubscribe(&second);
                Collection!BridgePort().subscribe(&third);
            }
        }

        void second(BaseObject, CollectionEvent)
        {
            ++second_calls;
        }

        void third(BaseObject, CollectionEvent)
        {
            ++third_calls;
        }
    }
    Observer observer;
    Collection!BridgePort().subscribe(&observer.first);
    Collection!BridgePort().subscribe(&observer.second);
    auto unpublished = Collection!BridgePort().alloc("bridge-test-notifications");
    assert(unpublished.pvid(42) is null);
    assert(observer.first_calls == 0);
    Collection!BridgePort().add(unpublished);
    assert(observer.first_calls == 1 && observer.second_calls == 0 && observer.third_calls == 0);
    unpublished.subscribe(&observer.row_changed);
    assert(unpublished.pvid(43) is null);
    assert(observer.row_calls == 1);
    auto comment = "no membership change".make_string();
    unpublished.comment = comment;
    assert(observer.row_calls == 1);
    unpublished.disabled = true;
    assert(observer.row_calls == 2);
    assert(observer.first_calls == 1 && observer.third_calls == 0);
    Collection!BridgePort().remove(unpublished);
    assert(observer.first_calls == 2 && observer.third_calls == 1);
    free(unpublished);
    Collection!BridgePort().unsubscribe(&observer.first);
    Collection!BridgePort().unsubscribe(&observer.third);

    auto member = Collection!TestPort().create("bridge-test-member");
    auto port = Collection!BridgePort().alloc("bridge-test-membership");
    assert(port.bridge("bridge-test-master") is null);
    assert(port.interface_name(member.name[]) is null);
    Collection!BridgePort().add(port);
    member.start();
    assert(member.running && (member.flags & ObjectFlags.slave));
    auto link_downs = member.link_downs;
    register_packet_codec!Ethernet();
    StackPacket packet;
    ref frame = packet.init!Ethernet(null);
    frame.dst = MACAddress(0xff, 0xff, 0xff, 0xff, 0xff, 0xff);
    member.receive(&packet.packet);
    assert(member.rx_packets == 1 && member.rx_dropped == 1);
    auto master = Collection!BridgeInterface().create("bridge-test-master");
    assert(master.running && member.running && master.member_count == 1);
    member.receive(&packet.packet);
    assert(member.rx_packets == 2 && member.rx_dropped == 1);
    master.disabled = true;
    assert(member.running && (member.flags & ObjectFlags.slave));
    member.receive(&packet.packet);
    assert(member.rx_packets == 3 && member.rx_dropped == 2);
    master.destroy();
    assert(Collection!BridgePort().get(port.name[]) is port);
    member.receive(&packet.packet);
    assert(member.rx_packets == 4 && member.rx_dropped == 3);
    master = Collection!BridgeInterface().create("bridge-test-master");
    assert(master.running && member.running && master.member_count == 1);
    member.receive(&packet.packet);
    assert(member.rx_packets == 5 && member.rx_dropped == 3);
    assert(member.link_downs == link_downs);

    struct PacketObserver
    {
        BridgeInterface master;
        uint calls;
        void received(const(Packet)*, BaseInterface, PacketDirection, void*) nothrow @nogc
        {
            ++calls;
            master.disabled = true;
        }
    }
    PacketObserver packet_observer;
    packet_observer.master = master;
    PacketFilter filter;
    member.subscribe(&packet_observer.received, filter);
    member.receive(&packet.packet);
    assert(packet_observer.calls == 1 && member.running && !master.running);
    assert(member.rx_packets == 6 && member.rx_dropped == 4);
    member.receive(&packet.packet);
    assert(packet_observer.calls == 1 && member.rx_packets == 7 && member.rx_dropped == 5);
    member.unsubscribe(&packet_observer.received);
    master.disabled = false;
    Collection!BaseInterface().update_all();
    Collection!BaseInterface().update_all();
    assert(master.running);

    StackPacket link_local;
    ref link_frame = link_local.init!Ethernet(null);
    ulong dropped = master.rx_dropped;
    foreach (dst; [MACAddress.stp_multicast, MACAddress.lldp_multicast])
    {
        link_frame.dst = dst;
        member.receive(&link_local.packet);
    }
    assert(master.rx_dropped == dropped + 2);

    // A reflected frame must not move the bridge's own address to the port.
    link_frame.dst = MACAddress(0xff, 0xff, 0xff, 0xff, 0xff, 0xff);
    link_frame.src = master.mac;
    member.receive(&link_local.packet);
    ulong own = master.source_address(&link_local.packet);
    assert(master._address_table.get(own) == BridgeInterface._local_port);
    link_frame.src = MACAddress(2, 0, 0, 0, 0, 8);
    link_frame.dst = master.mac;
    ulong delivered = master.rx_packets;
    member.receive(&link_local.packet);
    assert(master.rx_packets == delivered + 1);

    // The same address is another station's on a VLAN where the bridge has no interface.
    master.vlan_filtering = true;
    port.ingress_filtering = false;
    link_frame.src = master.mac;
    link_frame.dst = MACAddress(0xff, 0xff, 0xff, 0xff, 0xff, 0xff);
    ulong native = own | (1UL << 48);
    master._address_table.insert(native, BridgeInterface._local_port);
    link_local.packet.vlan = 0;
    link_local.packet.vlan_tag = VlanTag.none;
    member.receive(&link_local.packet);
    assert(master._address_table.get(native) == BridgeInterface._local_port);
    link_local.packet.vlan = 20;
    link_local.packet.vlan_tag = VlanTag._8100;
    member.receive(&link_local.packet);
    assert(master._address_table.get(own | (20UL << 48)) == 0);
    port.ingress_filtering = true;
    master.vlan_filtering = false;

    member.disabled = true;
    assert(master.running);
    member.destroy();
    assert(master.running && master.member_count == 0);
    assert(Collection!BridgePort().get(port.name[]) is port);
    member = Collection!TestPort().create("bridge-test-member");
    assert(member.running && master.member_count == 1);

    struct Completion
    {
        uint calls;
        MessageState state;
        void completed(int, MessageState value) nothrow @nogc
        {
            ++calls;
            state = value;
        }
    }
    Completion completion;
    packet.vlan_tag = VlanTag._8100;
    packet.vlan = 42;
    assert(!master.classify_vlan(&packet.packet, port));
    assert(!master.prepare_egress(&packet.packet, port));
    assert(port.pvid(42) is null);
    assert(master.classify_vlan(&packet.packet, port));
    assert(master.prepare_egress(&packet.packet, port));
    packet.vlan = 0;
    int tag = master.transmit(&packet.packet, &completion.completed, null);
    assert(tag > 0 && member.pending);
    port.destroy();
    assert(!member.pending && completion.calls == 1 && completion.state == MessageState.aborted);
    assert(master.running && master.member_count == 0);
    assert(!(member.flags & ObjectFlags.slave));
    master.destroy();

    auto dynamic_master = Collection!BridgeInterface().create("bridge-test-dynamic", ObjectFlags.dynamic);
    port = Collection!BridgePort().alloc("bridge-test-dynamic-membership");
    assert(port.bridge(dynamic_master.name[]) is null);
    assert(port.interface_name(member.name[]) is null);
    Collection!BridgePort().add(port);
    assert(port.flags & ObjectFlags.dynamic);
    dynamic_master.destroy();
    assert(Collection!BridgePort().get("bridge-test-dynamic-membership") is null);
    assert(!(member.flags & ObjectFlags.slave));
    master = Collection!BridgeInterface().create("bridge-test-offload");
    port = Collection!BridgePort().alloc("bridge-test-offload-port");
    assert(port.bridge(master.name[]) is null);
    assert(port.interface_name(member.name[]) is null);
    Collection!BridgePort().add(port);
    member.start();
    packet.eth.src = MACAddress(2, 0, 0, 0, 0, 9);
    packet.eth.dst = master.mac;
    master._cpu.active = true;
    master.cpu_port_incoming(&packet.packet);
    ulong learned = master.source_address(&packet.packet);
    assert(master._address_table.get(learned) == master._cpu_port);
    packet.eth.src = master.mac;
    packet.eth.dst = MACAddress(0xff, 0xff, 0xff, 0xff, 0xff, 0xff);
    master.cpu_port_incoming(&packet.packet);
    assert(master._address_table.get(master.source_address(&packet.packet)) == BridgeInterface._local_port);
    packet.eth.src = MACAddress(2, 0, 0, 0, 0, 9);
    packet.eth.dst = master.mac;
    delivered = master.rx_packets;
    master.cpu_port_incoming(&packet.packet);
    assert(master.rx_packets == delivered + 1);
    master.detach_cpu_port();
    assert(master._address_table.get(learned) == -1);
    packet.eth.dst = packet.eth.src;
    packet.eth.src = master.mac;
    uint before = member.sends;
    assert(master.transmit(&packet.packet, null, null) == 0);
    assert(member.sends == before + 1);
    port.destroy();
    master.destroy();

    struct ReentrantCompletion
    {
        BridgePort port;
        BridgeInterface master;
        uint calls;
        bool destroy_master;
        void completed(int, MessageState) nothrow @nogc
        {
            ++calls;
            if (destroy_master)
                master.destroy();
            else
                port.destroy();
        }
    }
    foreach (mode; 0 .. 8)
    {
        master = Collection!BridgeInterface().create("bridge-test-reentrant");
        port = Collection!BridgePort().alloc("bridge-test-reentrant-port");
        assert(port.bridge(master.name[]) is null);
        assert(port.interface_name(member.name[]) is null);
        Collection!BridgePort().add(port);
        member.start();
        TestPort second;
        BridgePort second_port;
        if (mode >= 4)
        {
            second = Collection!TestPort().create("bridge-test-second");
            second_port = Collection!BridgePort().alloc("bridge-test-second-port");
            assert(second_port.bridge(master.name[]) is null);
            assert(second_port.interface_name(second.name[]) is null);
            Collection!BridgePort().add(second_port);
            second.start();
        }
        ReentrantCompletion reentrant;
        reentrant.port = port;
        reentrant.master = master;
        reentrant.destroy_master = mode % 4 == 1;
        packet.eth.dst = MACAddress(0xff, 0xff, 0xff, 0xff, 0xff, 0xff);
        tag = master.transmit(&packet.packet, &reentrant.completed, null);
        assert(tag > 0);
        if (mode % 4 < 2)
        {
            auto complete = member.pending;
            member.pending = null;
            complete(17, MessageState.complete);
            if (second)
            {
                assert(reentrant.calls == 0);
                complete = second.pending;
                second.pending = null;
                complete(17, MessageState.complete);
            }
        }
        else if (mode % 4 == 2)
        {
            master.disabled = true;
            assert(master.shutdown() == CompletionStatus.complete);
        }
        else
            master.abort(tag);
        assert(reentrant.calls == 1 && master._tracking_active is null);
        uint free_count;
        for (auto entry = master._tracking_free; entry; entry = entry.next)
            assert(++free_count <= master._tracking_batch_size);
        assert(free_count == master._tracking_batch_size);
        if (Collection!BridgePort().get("bridge-test-reentrant-port"))
            port.destroy();
        if (Collection!BridgeInterface().get("bridge-test-reentrant"))
            master.destroy();
        if (second_port)
        {
            second_port.destroy();
            second.destroy();
        }
    }

    static if (has!"eth_switch")
    {
        master = Collection!BridgeInterface().create("bridge-test-domain");
        port = Collection!BridgePort().alloc("bridge-test-domain-port");
        assert(port.bridge(master.name[]) is null);
        assert(port.interface_name(member.name[]) is null);
        Collection!BridgePort().add(port);
        member.start();
        auto peer = Collection!TestPort().create("bridge-test-peer");
        auto peer_port = Collection!BridgePort().alloc("bridge-test-peer-port");
        assert(peer_port.bridge(master.name[]) is null);
        assert(peer_port.interface_name(peer.name[]) is null);
        Collection!BridgePort().add(peer_port);
        peer.start();

        StackPacket flood;
        ref flood_frame = flood.init!Ethernet(null);
        flood_frame.src = MACAddress(2, 0, 0, 0, 0, 1);
        flood_frame.dst = MACAddress(0xff, 0xff, 0xff, 0xff, 0xff, 0xff);
        StackPacket answer;
        ref answer_frame = answer.init!Ethernet(null);
        answer_frame.src = MACAddress(2, 0, 0, 0, 0, 2);
        answer_frame.dst = flood_frame.dst;

        uint peer_sends = peer.sends, member_sends = member.sends;
        delivered = master.rx_packets;
        member.receive(&flood.packet);
        assert(peer.sends == peer_sends + 1 && master.rx_packets == delivered + 1);
        member.hw_domain = 1;
        peer.hw_domain = 1;
        member.receive(&flood.packet);
        peer.receive(&answer.packet);
        assert(peer.sends == peer_sends + 1 && member.sends == member_sends && master.rx_packets == delivered + 3);
        flood_frame.dst = answer_frame.src;
        member.receive(&flood.packet);
        assert(peer.sends == peer_sends + 1);
        peer.hw_domain = 2;
        member.receive(&flood.packet);
        assert(peer.sends == peer_sends + 2);
        peer.hw_domain = 1;
        flood_frame.src = master.mac;
        flood_frame.dst = answer_frame.dst;
        assert(master.transmit(&flood.packet, null, null) == 0);
        assert(peer.sends == peer_sends + 3 && member.sends == member_sends + 1);

        import driver.baremetal.eth_switch : group_ports;

        struct Chip
        {
            BaseInterface[3] ports;
            ubyte[3] groups;
            uint refusals;
            uint flushes;
        nothrow @nogc:
            void regroup(BridgeInterface)
            {
                group_ports(ports[], 1, true, &write);
            }
            void flush(BaseInterface)
            {
                ++flushes;
            }
            bool write(const(ubyte)[] value)
            {
                if (refusals)
                {
                    --refusals;
                    return false;
                }
                groups[] = value[];
                return true;
            }
        }
        Chip chip;
        chip.ports[0] = member;
        chip.ports[1] = peer;
        bool grouped(bool value)
            => chip.groups[0] == value && chip.groups[1] == value && port.hw_domain == value && peer_port.hw_domain == value;

        auto ports_hook = g_bridge_ports_changed;
        g_bridge_ports_changed = &chip.regroup;
        chip.regroup(master);
        assert(grouped(true));
        chip.refusals = 2;
        assert(master.vlan_filtering(true) !is null && !master.vlan_filtering && grouped(true));
        assert(master.vlan_filtering(true) is null && grouped(false));
        assert(master.vlan_filtering(false) is null && grouped(true));
        version (bridge_snooping)
        {
            master.igmp_snooping = true;
            assert(grouped(false));
            assert(master.dhcp_snooping(true) is null);
            master.igmp_snooping = false;
            assert(grouped(false));
            assert(master.dhcp_snooping(false) is null && grouped(true));

            chip.refusals = 2;
            assert(master.dhcp_snooping(true) !is null && !master.dhcp_snooping && grouped(true));
            chip.refusals = 1;
            assert(master.dhcp_snooping(true) is null && master.dhcp_snooping && grouped(false));
            assert(master.dhcp_snooping(false) is null && grouped(true));
        }
        version (bridge_rstp)
        {
            chip.refusals = 2;
            assert(master.rstp(true) !is null && !master.rstp && !master._tree_running && grouped(true));
            chip.refusals = 1;
            assert(master.rstp(true) is null && master._tree_running && grouped(false));

            // The chip only switches between the ports that the tree opened
            auto flushed_hook = g_bridge_port_flushed;
            g_bridge_port_flushed = &chip.flush;
            master.tree_state_changed(&port._tree_port, PortState.learning);
            assert(grouped(false));
            master.tree_state_changed(&port._tree_port, PortState.forwarding);
            assert(chip.groups[0] && !chip.groups[1] && port.hw_domain && !peer_port.hw_domain);
            master.flush_tree_port(&peer_port._tree_port);
            assert(chip.flushes == 0);
            master.tree_state_changed(&peer_port._tree_port, PortState.forwarding);
            assert(grouped(true));
            master.flush_tree_port(&peer_port._tree_port);
            assert(chip.flushes == 1);
            master.tree_state_changed(&port._tree_port, PortState.discarding);
            assert(!chip.groups[0] && chip.groups[1] && !port.hw_domain && peer_port.hw_domain);
            chip.refusals = 2;
            master.tree_state_changed(&peer_port._tree_port, PortState.discarding);
            static immutable ubyte[39] silenced;
            peer_sends = peer.sends;
            master.send_bpdu(&peer_port._tree_port, silenced[]);
            assert(peer_port.hw_domain && peer.sends == peer_sends);
            chip.regroup(master);
            master.send_bpdu(&peer_port._tree_port, silenced[]);
            assert(!peer_port.hw_domain && peer.sends == peer_sends + 1);
            g_bridge_port_flushed = flushed_hook;
            assert(master.rstp(false) is null && grouped(true));

            // A port that the chip still forwards for stays out of its next bridge's tree
            auto tree = Collection!BridgeInterface().create("bridge-test-domain-tree");
            assert(tree.rstp(true) is null && tree._tree_running);
            chip.refusals = uint.max;
            peer_sends = peer.sends;
            assert(peer_port.bridge(tree.name[]) is null);
            assert(tree.member_count == 1 && peer.hw_domain);
            assert(peer_port.role == PortRole.disabled && peer_port.state == PortState.discarding && peer.sends == peer_sends);
            chip.refusals = 0;
            chip.regroup(tree);
            assert(!peer.hw_domain);
            assert(peer_port.role == PortRole.designated && peer_port.state == PortState.discarding && peer.sends > peer_sends);
            assert(peer_port.bridge(master.name[]) is null && grouped(true));
            tree.destroy();
        }

        static if (has!"lag")
        {
            import router.iface.lag : LAGInterface, LAGMode;

            static final class Jack : EthernetInterface
            {
                enum type_name = "bridge-test-jack";
            nothrow @nogc:

                ~this() {}
                this(CID id, ObjectFlags flags = ObjectFlags.none)
                {
                    super(collection_type_info!Jack, id, flags);
                }

                override bool carrier() const
                    => true;
                override int wire_send(const(ubyte)[])
                    => 0;
            }

            // the chip sees a LAG as the one member that carries its traffic
            Jack first = Collection!Jack().create("bridge-test-jack-a");
            Jack second = Collection!Jack().create("bridge-test-jack-b");
            LAGInterface lag = Collection!LAGInterface().create("bridge-test-lag");
            assert(lag.interfaces(first, second) is null);
            Collection!BaseInterface().update_all();
            Collection!BaseInterface().update_all();
            assert(lag.sole_active is first);
            chip.ports[0] = first;
            chip.ports[2] = second;
            assert(port.interface_name(lag.name[]) is null);
            assert(grouped(true) && !chip.groups[2]);

            chip.refusals = 2;
            lag.mode = LAGMode.balanced;
            assert(lag.several_active && grouped(true));
            chip.regroup(master);
            assert(grouped(false) && !chip.groups[2]);
            lag.mode = LAGMode.failover;
            assert(grouped(true) && !chip.groups[2]);
            first.disabled = true;
            assert(chip.groups == [0, 2, 2] && port.hw_domain == 1 && peer_port.hw_domain == 1);
        }

        peer_port.destroy();
        port.destroy();
        assert(!member.hw_domain && !peer.hw_domain);
        g_bridge_ports_changed = ports_hook;
        peer.destroy();
        static if (has!"lag")
        {
            assert(!lag.hw_domain);
            lag.destroy();
            first.destroy();
            second.destroy();
        }
        master.destroy();
    }

    version (bridge_snooping)
    {
        import urt.hash : internet_checksum;

        static immutable string[4] host_names = ["bridge-test-snoop-a", "bridge-test-snoop-b", "bridge-test-snoop-c", "bridge-test-snoop-d"];
        static immutable string[4] port_names = ["bridge-test-snoop-pa", "bridge-test-snoop-pb", "bridge-test-snoop-pc", "bridge-test-snoop-pd"];
        master = Collection!BridgeInterface().create("bridge-test-snoop");
        master.igmp_snooping = true;
        master.dhcp_snooping = true;
        TestPort[4] hosts;
        BridgePort[4] ports;
        foreach (i; 0 .. 4)
        {
            hosts[i] = Collection!TestPort().create(host_names[i]);
            ports[i] = Collection!BridgePort().alloc(port_names[i]);
            assert(ports[i].bridge(master.name[]) is null);
            assert(ports[i].interface_name(hosts[i].name[]) is null);
            Collection!BridgePort().add(ports[i]);
            hosts[i].start();
        }

        static immutable ubyte[4] group = [239, 1, 2, 3];
        MonoTime now = getTime();
        uint deliver(uint host, const(ubyte)[] ip, EtherType type, MACAddress dst)
        {
            StackPacket sent;
            ref eth = sent.init!Ethernet(ip, now);
            eth.dst = dst;
            eth.src = MACAddress(2, 0, 0, 0, 0, cast(ubyte)host);
            eth.ether_type = type;
            uint[4] earlier;
            foreach (i, h; hosts)
                earlier[i] = h.sends;
            hosts[host].receive(&sent.packet);
            uint reached;
            foreach (i, h; hosts)
                reached |= (h.sends - earlier[i]) << i;
            return reached;
        }

        uint carry(uint host, ubyte protocol, ubyte type, ubyte port, MACAddress dst)
        {
            ubyte[28] ip;
            ip[0] = 0x45;
            ip[3] = ip.length;
            ip[9] = protocol;
            ip[20] = type;
            ip[21] = port;
            if (type != 0x11)
                ip[24 .. 28] = group[];
            ushort sum = internet_checksum(ip[20 .. 28]);
            ip[22] = cast(ubyte)(sum >> 8);
            ip[23] = cast(ubyte)sum;
            return deliver(host, ip[], EtherType.ip4, dst);
        }

        // a DHCPv6 advertise, or the solicit it answers
        uint dhcp6(uint host, bool server)
        {
            ubyte[52] ip;
            ip[0] = 0x60;
            ip[5] = 12;
            ip[6] = 17;
            ip[7] = 64;
            ip[8] = ip[24] = 0xFE;
            ip[9] = ip[25] = 0x80;
            ip[40] = ip[42] = 2;
            ip[41] = server ? 35 : 34;
            ip[43] = server ? 34 : 35;
            ip[45] = 12;
            ip[48] = server ? 2 : 1;
            return deliver(host, ip[], EtherType.ip6, MACAddress(0x33, 0x33, 0, 1, 0, 2));
        }

        MACAddress group_mac = MACAddress(0x01, 0x00, 0x5E, 1, 2, 3);
        assert(carry(1, 2, 0x11, 0, group_mac) == 0b1101);
        assert(carry(2, 2, 0x16, 0, group_mac) == 0b0010);
        now = now + 10.seconds;
        assert(carry(1, 17, 0, 0, group_mac) == 0b0100);
        assert(carry(3, 17, 0, 0, group_mac) == 0b0110);
        assert(carry(1, 17, 0, 0, MACAddress.broadcast) == 0b1101);

        assert(carry(3, 17, 0, 67, MACAddress.broadcast) == 0);
        assert(dhcp6(3, true) == 0 && dhcp6(3, false) == 0b0111);
        ports[3].trusted = true;
        assert(carry(3, 17, 0, 67, MACAddress.broadcast) == 0b0111);
        assert(dhcp6(3, true) == 0b0111);

        ports[0].destroy();
        assert(carry(1, 17, 0, 0, group_mac) == 0b0100);
        assert(carry(3, 17, 0, 0, group_mac) == 0b0110);
        assert(master._members[master._snoop.groups[1].members[0].port].interface_name == host_names[2]);

        ports[1].destroy();
        ports[2].destroy();
        ports[3].destroy();
        foreach (h; hosts)
            h.destroy();
        master.destroy();
    }
    version (bridge_rstp)
    {
        static immutable string[3] leg_names = ["bridge-test-rstp-a", "bridge-test-rstp-b", "bridge-test-rstp-c"];
        static immutable string[3] leg_port_names = ["bridge-test-rstp-pa", "bridge-test-rstp-pb", "bridge-test-rstp-pc"];
        master = Collection!BridgeInterface().create("bridge-test-rstp");
        TestPort[3] legs;
        BridgePort[3] leg_ports;
        foreach (i; 0 .. 3)
        {
            legs[i] = Collection!TestPort().create(leg_names[i]);
            leg_ports[i] = Collection!BridgePort().alloc(leg_port_names[i]);
            assert(leg_ports[i].bridge(master.name[]) is null);
            assert(leg_ports[i].interface_name(legs[i].name[]) is null);
            Collection!BridgePort().add(leg_ports[i]);
            legs[i].start();
        }

        StackPacket data;
        ref data_frame = data.init!Ethernet(null);
        ulong source(size_t leg)
            => MACAddress(2, 0, 0, 0, 1, cast(ubyte)leg).ul | (ulong(PacketType.ethernet) << 60);
        uint sent_by(scope void delegate() nothrow @nogc act)
        {
            uint[3] earlier;
            foreach (i, leg; legs)
                earlier[i] = leg.sends;
            act();
            uint reached;
            foreach (i, leg; legs)
                reached |= (leg.sends - earlier[i]) << i;
            return reached;
        }
        uint broadcast(size_t leg)
        {
            data_frame.dst = MACAddress.broadcast;
            data_frame.src = MACAddress(2, 0, 0, 0, 1, cast(ubyte)leg);
            return sent_by(() { legs[leg].receive(&data.packet); });
        }
        uint send_local(MACAddress dst, bool tracked)
        {
            data_frame.dst = dst;
            data_frame.src = master.mac;
            return sent_by(() { master.transmit(&data.packet, tracked ? &completion.completed : null, null); });
        }
        // A designated port of the bridge 1000.02:00:00:00:00:01 sends this, padded to the shortest ethernet frame
        static ubyte[46] test_bpdu(ubyte port, ubyte flags)
        {
            ubyte[39] bpdu = [0x42, 0x42, 3, 0, 0, 2, 2, flags,
                              0x10, 0, 2, 0, 0, 0, 0, 1, 0, 0, 0, 0,
                              0x10, 0, 2, 0, 0, 0, 0, 1, 0x80, port,
                              0, 0, 20, 0, 2, 0, 15, 0, 0];
            ubyte[46] padded;
            padded[0 .. bpdu.length] = bpdu[];
            return padded;
        }
        void hear_root(size_t leg, ubyte flags = 0x3C, ushort length = 39)
        {
            ubyte[46] bpdu = test_bpdu(cast(ubyte)(leg + 1), flags);
            StackPacket heard;
            ref heard_frame = heard.init!Ethernet(bpdu[]);
            heard_frame.dst = MACAddress.stp_multicast;
            heard_frame.src = MACAddress(2, 0, 0, 0, 0, 1);
            heard_frame.ether_type = length;
            legs[leg].receive(&heard.packet);
        }

        struct Offload
        {
            BridgeInterface bridge;
            bool released;
        nothrow @nogc:
            void ports_changed(BridgeInterface changed)
            {
                released |= changed is bridge && changed.software_only && !changed._tree_running;
            }
        }
        auto offload = Offload(master);
        auto ports_changed = g_bridge_ports_changed;
        g_bridge_ports_changed = &offload.ports_changed;

        assert(broadcast(0) == 0b110);
        uint sent = legs[0].sends;
        assert(master.rstp(true) is null && legs[0].sends > sent);
        assert(master.software_only && master.root_port.length == 0);

        // Whatever switches for the bridge is told to stop before the tree starts
        assert(offload.released);
        g_bridge_ports_changed = ports_changed;

        // Ports that discard neither forward, deliver nor learn
        foreach (ref leg_port; leg_ports)
            assert(leg_port.role == PortRole.designated && leg_port.state == PortState.discarding);
        delivered = master.rx_packets;
        master._address_table.remove(source(0));
        assert(broadcast(0) == 0 && master.rx_packets == delivered && master._address_table.get(source(0)) == -1);
        assert(send_local(MACAddress.broadcast, false) == 0 && send_local(MACAddress.broadcast, true) == 0);

        // A type field that is no length, or is too long or too short for the BPDU, makes it no BPDU
        static immutable ushort[4] bad_lengths = [EtherType.ip4, 47, 38, 0];
        foreach (length; bad_lengths)
        {
            hear_root(0, 0x3C, length);
            assert(master.root_port.length == 0 && master.rx_packets == delivered);
        }

        // Two links to the root: one is used. The third port hears nobody and becomes an edge port.
        hear_root(0);
        assert(master.root_port == leg_names[0]);
        hear_root(1);
        master.run_tree(getTime() + 4.seconds);
        assert(master.root_port == leg_names[0] && master.root_path_cost == 20_000);
        assert(master.root_id == "1000.02:00:00:00:00:01");
        assert(leg_ports[0].role == PortRole.root && leg_ports[0].state == PortState.forwarding);
        assert(leg_ports[1].role == PortRole.alternate && leg_ports[1].state == PortState.discarding);
        assert(leg_ports[2].role == PortRole.designated && leg_ports[2].state == PortState.forwarding);
        delivered = master.rx_packets;
        assert(broadcast(1) == 0 && master.rx_packets == delivered && master._address_table.get(source(1)) == -1);
        assert(broadcast(0) == 0b100 && master.rx_packets == delivered + 1 && master._address_table.get(source(0)) == 0);
        assert(send_local(MACAddress.broadcast, false) == 0b101 && send_local(MACAddress.broadcast, true) == 0b101);
        master._address_table.insert(source(1), 1);
        assert(send_local(MACAddress(2, 0, 0, 0, 1, 1), false) == 0 && send_local(MACAddress(2, 0, 0, 0, 1, 1), true) == 0);
        assert(send_local(MACAddress(2, 0, 0, 0, 1, 0), false) == 0b001 && send_local(MACAddress(2, 0, 0, 0, 1, 0), true) == 0b001);

        // The other link takes over, and what was learned on the lost one is forgotten
        legs[0].disabled = true;
        assert(master.root_port == leg_names[1] && leg_ports[0].state == PortState.discarding && leg_ports[1].state == PortState.forwarding);
        assert(master._address_table.get(source(0)) == -1);

        // Removing a port moves the others, but not their place in the tree
        leg_ports[0].destroy();
        assert(master.root_port == leg_names[1] && leg_ports[1]._tree_number == 2 && broadcast(2) == 0b010);

        assert(master.priority(4095) !is null && master.priority(0) is null);
        assert(master.root_port.length == 0 && master.root_path_cost == 0);

        assert(master.rstp(false) is null);
        foreach (leg_port; leg_ports[1 .. 3])
            assert(leg_port.role == PortRole.disabled && leg_port.state == PortState.forwarding);
        assert(broadcast(1) == 0b100);

        // A port that hears a bridge but gets no agreement learns for a while before it forwards
        assert(master.rstp(true) is null);
        hear_root(1, 0x0C);
        immutable MonoTime started = getTime();
        master.run_tree(started + 4.seconds);
        assert(leg_ports[1].state == PortState.discarding && leg_ports[2].state == PortState.forwarding);
        master.run_tree(started + 21.seconds);
        assert(leg_ports[1].state == PortState.learning);
        master._address_table.remove(source(1));
        delivered = master.rx_packets;
        assert(broadcast(1) == 0 && master.rx_packets == delivered && master._address_table.get(source(1)) == 0);
        assert(broadcast(2) == 0 && master.rx_packets == delivered + 1);
        assert(send_local(MACAddress.broadcast, false) == 0b100 && send_local(MACAddress.broadcast, true) == 0b100);
        assert(send_local(MACAddress(2, 0, 0, 0, 1, 1), false) == 0 && send_local(MACAddress(2, 0, 0, 0, 1, 1), true) == 0);
        master.run_tree(started + 37.seconds);
        assert(leg_ports[1].state == PortState.forwarding && broadcast(1) == 0b100 && broadcast(2) == 0b010);

        leg_ports[1].destroy();
        leg_ports[2].destroy();
        foreach (leg; legs)
            leg.destroy();
        master.destroy();
    }
    version (bridge_rstp) version (wifi_radio)
    {
        final class TestWlan(bool ap) : WLANBaseInterface
        {
            enum type_name = ap ? "bridge-test-ap" : "bridge-test-wlan";
        nothrow @nogc:

            ~this() {}
            this(CID id, ObjectFlags flags = ObjectFlags.none)
            {
                super(collection_type_info!(typeof(this)), id, flags, ap);
            }

            void start()
            {
                if (!running)
                    set_state(State.validate);
                set_state(State.starting);
            }

            override bool validate() const
                => true;

            override int wire_send(const(ubyte)[])
            {
                ++sends;
                return 0;
            }

            uint sends;
        }

        void check_defaults(bool ap)()
        {
            auto wlan = Collection!(TestWlan!ap)().create("bridge-test-radio");
            auto wlan_port = Collection!BridgePort().alloc("bridge-test-radio-port");
            assert(wlan_port.interface_name(wlan.name[]) is null);
            PortConfig config = wlan_port.tree_config;
            assert(config.path_cost == 1_000_000 && config.edge == ap && config.auto_edge && config.point_to_point == !ap);
            wlan_port.edge = PortChoice.no;
            wlan_port.point_to_point = PortChoice.yes;
            assert(wlan_port.path_cost(5) is null);
            config = wlan_port.tree_config;
            assert(config.path_cost == 5 && !config.edge && !config.auto_edge && config.point_to_point);
            free(wlan_port);
            wlan.destroy();
        }
        check_defaults!true();
        check_defaults!false();

        master = Collection!BridgeInterface().create("bridge-test-air");
        assert(master.rstp(true) is null);
        auto ap = Collection!(TestWlan!true)().create("bridge-test-air-ap");
        auto ap_port = Collection!BridgePort().alloc("bridge-test-air-port");
        assert(ap_port.bridge(master.name[]) is null);
        assert(ap_port.interface_name(ap.name[]) is null);
        Collection!BridgePort().add(ap_port);
        ap.start();

        void hear_air(MACAddress dst, ushort type, const(ubyte)[] payload)
        {
            ubyte[60] frame;
            auto src = MACAddress(2, 0, 0, 0, 0, 1);
            frame[0 .. 6] = dst.b[];
            frame[6 .. 12] = src.b[];
            frame[12] = cast(ubyte)(type >> 8);
            frame[13] = cast(ubyte)type;
            frame[14 .. 14 + payload.length] = payload[];
            ap.on_radio_rx(frame[], getTime());
        }
        bool delivers()
        {
            auto earlier = master.rx_packets;
            hear_air(MACAddress.broadcast, EtherType.ip4, null);
            return master.rx_packets == earlier + 1;
        }
        bool reaches_air()
        {
            StackPacket data_out;
            ref out_frame = data_out.init!Ethernet(null);
            out_frame.dst = MACAddress.broadcast;
            out_frame.src = master.mac;
            uint earlier = ap.sends;
            master.transmit(&data_out.packet, null, null);
            return ap.sends == earlier + 1;
        }

        // An access point forwards at once, until a bridge behind it claims to forward as well
        assert(master.priority(0) is null);
        assert(ap_port.role == PortRole.designated && ap_port.state == PortState.forwarding && delivers() && reaches_air());
        ubyte[46] bpdu = test_bpdu(1, 0x3C);
        hear_air(MACAddress.stp_multicast, 39, bpdu[]);
        assert(ap_port.role == PortRole.designated && ap_port.state == PortState.discarding && !delivers() && !reaches_air());

        // One bridge's agreement says nothing about the others that may share the air
        bpdu = test_bpdu(1, 0x78);
        hear_air(MACAddress.stp_multicast, 39, bpdu[]);
        assert(ap_port.state == PortState.discarding);
        ap_port.point_to_point = PortChoice.yes;
        hear_air(MACAddress.stp_multicast, 39, bpdu[]);
        assert(ap_port.state == PortState.forwarding && delivers() && reaches_air());

        ap_port.destroy();
        ap.destroy();
        master.destroy();
    }
    member.destroy();
}
