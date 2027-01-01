module protocol.tesla.master;

import urt.array;
import urt.endian;
import urt.log;
import urt.si;
import urt.string;
import urt.string.format;
import urt.time;
import urt.util;

import manager;
import manager.base;
import manager.collection;

import protocol.tesla.binding;
import protocol.tesla.iface;
import protocol.tesla.twc;

import router.iface;
import router.iface.packet;
import router.stream;

//version = DebugTWCMaster;
version = SerialCheck; // chargers have sent junk serial numbers: believe one only when it repeats, and log what they send

nothrow @nogc:


alias CentiAmps = Quantity!(ushort, ScaledUnit(Ampere, -2));


class TeslaTWCMaster : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("interface", iface),
                                 Prop!("stream", stream),
                                 Prop!("max-current", max_current));
nothrow @nogc:

    ~this() {}

    enum type_name = "tesla-twc-master";
    enum path = "/protocol/tesla/twc";
    enum collection_id = CollectionType.tesla_twc;

    enum ChargerState : ubyte
    {
        unknown,
        idle,
        stopped,
        scheduled,
        charging,
        error
    }

    struct Charger
    {
    nothrow @nogc:
        ObjectRef!TeslaTWCBinding binding;
        SysTime link_ready_at;
        ulong lifetime_energy; // Wh

        ushort id;
        ushort allocation;
        ushort offered_current;
        ushort reserved_current;
        ushort specified_max_current; // 0 = no runtime cap
        ushort device_max_current;
        ushort target_current;
        ushort charge_current_target;
        ushort current;
        ushort total_power;
        ushort[3] voltage;
        ushort[3] power;

        ubyte req_seq;
        bool unanswered; // the last heartbeat we sent
        TWCState state;
        ChargerState status;
        ubyte flags; // 1 = state, 2 = charge info, 4 = sn, 10 = connected, 20/40/80 = vin parts
        ubyte vin_attempts;
        ubyte verify_polls; // empty VIN1 replies still needed to believe the car has gone

        char[11] serial_number;
        version (SerialCheck)
        {
            char[11] last_serial;
            bool serial_seen;
        }
        char[17] vin;

        enum ushort min_current = 500;
        enum ubyte measured_current_flag = 8;

        const(char)[] name() const
            => tformat("twc_{0,04x}", id);

        ushort demand() const pure
        {
            ushort ceiling = specified_max_current ? min(specified_max_current, device_max_current) : device_max_current;
            return ceiling >= min_current ? min(ceiling, max(min_current, target_current)) : 0;
        }

        void acknowledge(ushort accepted, ushort measured) pure
        {
            charge_current_target = accepted;
            current = measured;
            if (accepted == offered_current)
                reserved_current = max(offered_current, measured);
            else
                reserved_current = max(reserved_current, max(accepted, measured));
        }

        void set_state(TWCState value, ushort accepted) pure
        {
            static immutable ChargerState[TWCState.max + 1] states = () {
                ChargerState[TWCState.max + 1] r;
                with (TWCState)
                {
                    r[Ready] = ChargerState.idle; // not sure if it's possible that the car is plugged in?
                    r[Charging] = r[RaisingCurrent] = r[LoweringCurrent] = r[LimitCurrent] = r[_A] = ChargerState.charging;
                    r[PluggedIn_DoNotCharge] = r[StartingToCharge] = ChargerState.stopped;
                    r[Busy] = ChargerState.stopped; // ???? what is this?
                    r[PluggedIn_ChargeScheduled] = ChargerState.scheduled;
                    r[Error] = ChargerState.error;
                }
                return r;
            }();

            state = value;
            // it seems that if the charger is reporting a current, a car is connected
            status = value == TWCState.Ready && accepted ? ChargerState.stopped : states[value];
        }
    }

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!TeslaTWCMaster, id, flags);
        if (!is_remote)
            subscribe(&lifetime_change);

        import manager.system : node_id;
        _id_on_bus = cast(ushort)node_id();
        if (_id_on_bus == 0 || _id_on_bus == TWCFrame.broadcast)
            _id_on_bus = 0x7777;
    }


    inout(BaseInterface) iface() inout pure
        => _iface;
    void iface(BaseInterface value)
    {
        if (!_stream && _iface.get is value)
            return;
        release_iface();
        _iface = value;
        mark_set!(typeof(this), "interface")();
        restart();
    }

    final inout(Stream) stream() inout pure
        => _stream;
    final void stream(Stream value)
    {
        if (_stream.get is value)
            return;
        release_iface();
        _stream = value;
        mark_set!(typeof(this), "stream")();
        restart();
    }

    final Amps max_current() const pure
        => Amps(_max_current / 100.0f);
    final const(char)[] max_current(Amps value)
    {
        if (!(value.value >= 5 && value.value <= ushort.max / 100.0f))
            return "max-current must be between 5A and 655.35A";
        _max_current = (cast(CentiAmps)value).value;
        mark_set!(typeof(this), "max-current")();
        rebalance();
        return null;
    }

    override const(char)[] status_message() const
    {
        if (_state == State.init_failed || _state == State.failure)
            return super.status_message();
        if (!_iface || !_iface.running)
            return "Waiting for interface";
        if (_role == BusRole.listening)
            return "Listening for other masters";
        if (_role == BusRole.standby)
            return _standby_status ? _standby_status : "Standing by: another master on bus";
        return super.status_message();
    }

protected:
    override bool validate() const pure
        => _iface !is null || _stream !is null;

    override CompletionStatus startup()
    {
        if (_stream && !_iface)
        {
            const(char)[] n = Collection!BaseInterface().generate_name(name[]);
            TeslaInterface ti = Collection!TeslaInterface().alloc(n, ObjectFlags.dynamic);
            if (!ti)
            {
                log.error("could not create TWC interface '", n, "'");
                return CompletionStatus.error;
            }
            ti.stream = _stream.get;
            Collection!TeslaInterface().add(ti);
            _iface = ti;
        }

        BaseInterface i = _iface.get;
        if (!i || !i.running)
            return CompletionStatus.continue_;

        MonoTime now = getTime();

        if (!_subscribed)
        {
            import urt.crc;
            _sig = cast(ubyte)calculate_crc!(Algorithm.crc32_iso_hdlc)(i.name[]);

            i.subscribe(&incoming_packet, PacketFilter(type: PacketType.tesla_twc));
            i.subscribe(&iface_state_change);
            _subscribed = true;

            set_role(BusRole.listening);
            _listen_deadline = now + listen_window;
            foreach (ref c; _chargers)
                c.flags &= ~(1 | Charger.measured_current_flag);
        }

        if (_collision)
        {
            _collision = false;
            _listen_deadline = now + listen_window;
            log.error("config error: another master on the bus uses our id ", tformat("{0,04x}", _id_on_bus));
            _fail_reason = "config error: id collision on bus";
            return CompletionStatus.error;
        }

        // The listen window only counts link-up time.
        if (i.status.link_status != LinkStatus.up)
        {
            _listen_deadline = now + listen_window;
            return CompletionStatus.continue_;
        }
        if (now < _listen_deadline)
            return CompletionStatus.continue_;

        if (_other_master_heard != MonoTime() && now - _other_master_heard < takeover_timeout)
            set_role(BusRole.standby);
        else
        {
            set_role(BusRole.active);
            _round_robin_index = -10;
        }

        g_app.schedule(now + tick_interval, &tick);
        return CompletionStatus.complete;
    }

    override void online()
    {
        super.online();
        foreach (ref c; _chargers)
            spawn_binding(c);
        refresh_binding_access();
    }

    override void offline()
    {
        refresh_binding_access();
        super.offline();
    }

    override CompletionStatus shutdown()
    {
        g_app.cancel(&tick);
        close_iface();
        return CompletionStatus.complete;
    }

package:
    final bool has_agency() const pure
        => running && _role == BusRole.active;

    final Charger* find_charger(ushort slave_id)
    {
        foreach (ref c; _chargers)
        {
            if (c.id == slave_id)
                return &c;
        }
        return null;
    }

    final Charger* adopt(ushort slave_id, TeslaTWCBinding binding)
    {
        Charger* c = find_charger(slave_id);
        if (c && c.binding && c.binding.get !is binding)
            return null;
        if (!c)
            c = add_charger(slave_id);
        c.binding = binding;
        rebalance();
        return c;
    }

    final void detach(ushort slave_id, TeslaTWCBinding binding)
    {
        Charger* c = find_charger(slave_id);
        if (c && c.binding.get is binding)
            c.binding = null;
    }

    final void set_target_current(ushort slave_id, ushort current)
    {
        if (Charger* c = find_charger(slave_id))
            c.target_current = current;
        rebalance();
    }

    final void set_cap(ushort slave_id, ushort current)
    {
        if (Charger* c = find_charger(slave_id))
            c.specified_max_current = current;
        rebalance();
    }

private:
    enum Duration tick_interval = 400.msecs;
    enum Duration takeover_silence = 15.seconds;
    enum Duration echo_grace = 2.seconds;

    enum BusRole : ubyte
    {
        listening,
        active,
        standby
    }

    ObjectRef!BaseInterface _iface;
    ObjectRef!Stream _stream;
    bool _subscribed;

    ushort _max_current = 3200;
    ushort _id_on_bus;
    ubyte _sig;
    BusRole _role;
    bool _collision;

    ushort _other_master;
    MonoTime _other_master_heard;
    MonoTime _listen_deadline;
    MonoTime _last_tx;
    char[44] _status_buf;
    const(char)[] _standby_status;

    int _round_robin_index;

    Array!Charger _chargers;

    // two of ours standing off would otherwise take over in lockstep and collide forever
    Duration takeover_timeout() const pure
        => takeover_silence + msecs((_id_on_bus & 0xF) * 400);

    Duration listen_window() const pure
        => 5.seconds + takeover_timeout - takeover_silence;

    // only the stream-mode interface is ours to destroy; a user's is merely released
    void close_iface()
    {
        if (_subscribed)
        {
            _iface.unsubscribe(&incoming_packet);
            _iface.unsubscribe(&iface_state_change);
            _subscribed = false;
        }
        if (_stream)
        {
            if (BaseInterface i = _iface.get)
                i.destroy();
            _iface = null;
        }
    }

    void release_iface()
    {
        release_bindings();
        _chargers.clear();
        close_iface();
        _iface = null;
        _stream = null;
        _other_master = 0;
        _other_master_heard = MonoTime();
        _standby_status = null;
        _collision = false;
    }

    void release_bindings()
    {
        foreach (binding; Collection!TeslaTWCBinding().values)
            if (!binding.is_remote && binding.master is this && (binding.flags & ObjectFlags.dynamic))
                binding.destroy();
    }

    void lifetime_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.destroyed)
            release_bindings();
    }

    Charger* add_charger(ushort slave_id)
    {
        Charger* c = &_chargers.pushBack();
        c.id = slave_id;
        c.target_current = ushort.max;
        return c;
    }

    Charger* discover(ushort slave_id)
    {
        Charger* c = add_charger(slave_id);
        log.info("discovered charger '", c.name, "' on bus");
        if (running)
            spawn_binding(*c);
        return c;
    }

    void spawn_binding(ref Charger c)
    {
        foreach (binding; Collection!TeslaTWCBinding().values)
        {
            if (binding.master is this && binding.slave_id == c.id)
                return;
        }

        String name = Collection!TeslaTWCBinding().generate_name(c.name).make_string();
        TeslaTWCBinding b = Collection!TeslaTWCBinding().alloc(name[], ObjectFlags.dynamic);
        if (b)
        {
            b.master = this;
            b.slave_id = c.id;
            b.device = name.move;
            Collection!TeslaTWCBinding().add(b);
        }
        else
            log.error("could not spawn binding for charger '", name[], "'");
    }

    void set_role(BusRole role)
    {
        _role = role;
        refresh_binding_access();
    }

    void refresh_binding_access()
    {
        foreach (ref c; _chargers)
            if (TeslaTWCBinding binding = c.binding.get)
                binding.refresh_access(has_agency);
    }

    void rebalance()
    {
        uint remaining = _max_current;
        foreach (ref c; _chargers)
            c.allocation = 0;
        uint eligible;
        foreach (ref c; _chargers)
            if ((c.flags & 1) && c.demand >= Charger.min_current)
                ++eligible;
        // TODO: admission and stop policy when the fleet cannot fit its minimum grants.
        if (eligible * Charger.min_current > remaining)
            return;
        foreach (ref c; _chargers)
            if ((c.flags & 1) && c.demand >= Charger.min_current)
            {
                c.allocation = Charger.min_current;
                remaining -= Charger.min_current;
            }
        while (remaining)
        {
            uint hungry;
            foreach (ref c; _chargers)
                if (c.allocation && c.allocation < c.demand)
                    ++hungry;
            if (!hungry)
                break;
            uint share = max(1u, remaining / hungry);
            foreach (ref c; _chargers)
                if (c.allocation && c.allocation < c.demand)
                {
                    ushort extra = cast(ushort)min(remaining, min(share, uint(c.demand - c.allocation)));
                    c.allocation += extra;
                    remaining -= extra;
                }
        }
    }

    ushort next_offer(ref const Charger charger) const pure
    {
        if (!charger.allocation)
            return 0;
        if (charger.allocation <= charger.reserved_current)
            return charger.allocation;
        uint reserved;
        foreach (ref c; _chargers)
        {
            if (!(c.flags & 1))
                return min(charger.offered_current, charger.allocation);
            if (&c !is &charger)
                reserved += c.reserved_current;
        }
        uint available = reserved < _max_current ? _max_current - reserved : 0;
        ushort offer = cast(ushort)min(charger.allocation, available);
        return offer >= Charger.min_current ? offer : 0;
    }

    void tick(MonoTime scheduled)
    {
        if (!running)
            return;
        g_app.schedule(scheduled + tick_interval, &tick);

        BaseInterface i = _iface.get;
        if (!i || i.status.link_status != LinkStatus.up)
            return;

        if (_role == BusRole.standby)
        {
            if (scheduled - _other_master_heard < takeover_timeout)
                return;
            log.info("master ", tformat("{0,04x}", _other_master), " silent; taking over the bus");
            set_role(BusRole.active);
            _round_robin_index = -10;
            write_status();
        }

        take_turn();
    }

    // one message goes out every tick
    void take_turn()
    {
        if (_round_robin_index < 0)
        {
            send_twc_message(TWCFrame.broadcast, ++_round_robin_index <= -5 ? TWCMessageType.MasterLinkReady1 : TWCMessageType.MasterLinkReady2, cast(ushort)(_sig << 8));
            return;
        }

        if (_chargers.empty)
            return;

        Charger* c = &_chargers[_round_robin_index++];
        if (_round_robin_index >= _chargers.length)
            _round_robin_index = 0;

        // send heartbeats until the device responds
        if (c.unanswered)
            c.req_seq = 0;

        if (c.req_seq & 1)
        {
            send_twc_message(c.id, next_request(*c), c.id);
            return;
        }

        version (DebugTWCMaster)
            writeDebugf("Charger {0} - SN: {1}\n   {2}/{3}/{4}V  {5}A({6}A)  {7}W - {8}\n   VIN {9}", c.name, c.serial_number[], c.voltage[0], c.voltage[1], c.voltage[2], cast(float)c.current/100, cast(float)c.offered_current / 100, c.total_power, c.status, c.vin[]);

        c.unanswered = true;
        ++c.req_seq;

        ushort offer = next_offer(*c);
        if (offer < Charger.min_current || (offer == c.offered_current && offer == c.charge_current_target && c.state != TWCState.StartingToCharge))
        {
            send_twc_message(c.id, TWCMessageType.MasterHeartbeat, c.id);
            return;
        }

        TWCState command = c.state == TWCState.StartingToCharge ? TWCState.StartingToCharge :
            c.status == ChargerState.charging ? TWCState.LimitCurrent : TWCState.Busy;
        if (send_twc_message(c.id, TWCMessageType.MasterHeartbeat, c.id, command, offer) >= 0)
            record_offer(*c, offer);
    }

    // requests take turns with heartbeats; req_seq holds the step of the cycle in its upper bits
    TWCMessageType next_request(ref Charger c)
    {
        static immutable TWCMessageType[5] requests = [
            TWCMessageType.ReqChargeInfo, TWCMessageType.ReqTWCSerialNumber,
            TWCMessageType.ReqVIN1, TWCMessageType.ReqVIN2, TWCMessageType.ReqVIN3
        ];

        uint step = c.req_seq >> 1;
        if (step == 1 && (c.flags & 4))
            step = 2;
        uint request = step;
        if (step >= 2)
        {
            if (c.verify_polls)
                request = step = 2; // re-poll VIN1 to confirm the car is still plugged in
            else if ((c.flags & 0x10) == 0 || (c.flags & 0xE0) == 0xE0 || c.vin_attempts >= 10)
                request = step = 0;
            else
            {
                // the first part still missing, so a lost reply is asked for again
                request = 2;
                while (c.flags & (0x08 << request))
                    ++request;
            }
        }
        c.req_seq = step == 4 ? 0 : cast(ubyte)(step + 1 << 1);
        return requests[request];
    }

    void record_offer(ref Charger c, ushort offer)
    {
        c.offered_current = offer;
        c.reserved_current = max(c.reserved_current, offer);
        if (TeslaTWCBinding binding = c.binding.get)
            binding.push_samples(c, TeslaTWCBinding.Push.offer);
    }

    // link ready carries our signature where the others carry the receiver
    int send_twc_message(ushort dst, TWCMessageType type, ushort receiver, TWCState command = TWCState.Ready, ushort current = 0)
    {
        ubyte[15] message = 0;
        message[0..2] = (cast(ushort)type).nativeToBigEndian;
        message[2..4] = _id_on_bus.nativeToBigEndian;
        message[4..6] = receiver.nativeToBigEndian;
        message[6] = command;
        message[7..9] = current.nativeToBigEndian;

        _last_tx = getTime();
        StackPacket p;
        ref TWCFrame twc = p.init!TWCFrame(message[]);
        twc.src = _id_on_bus;
        twc.dst = dst;
        return _iface.forward(&p.packet);
    }

    void iface_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart_deferred();
    }

    void incoming_packet(const(Packet)* p, BaseInterface iface, PacketDirection dir, void* user_data)
    {
        ref const twc = p.hdr!TWCFrame;

        TWCMessage msg = TWCMessage(cast(const(ubyte)[])p.data);
        if (!msg.valid)
            return;

        if (msg.from_master)
        {
            if (msg.sender == _id_on_bus)
            {
                // our own id heard while we are silent, and past any late echo of our last frames, is
                // another node configured with it
                if (_role != BusRole.active && getTime() - _last_tx > echo_grace)
                {
                    _collision = true;
                    if (running)
                        restart();
                }
                return;
            }
            if (msg.sender != _other_master)
            {
                _other_master = msg.sender;
                _standby_status = format(_status_buf, "Standing by: master {0,04x} on bus", _other_master);
            }
            _other_master_heard = getTime();
            if (_role == BusRole.active)
            {
                log.warning("another master ", tformat("{0,04x}", msg.sender), " on the bus; standing down");
                set_role(BusRole.standby);
                write_status();
            }
            if (_role != BusRole.active && msg.type == TWCMessageType.MasterHeartbeat && msg.offered_current >= Charger.min_current)
                if (Charger* c = find_charger(msg.receiver))
                    record_offer(*c, msg.offered_current);
            return;
        }

        Charger* slave = find_charger(msg.sender);
        if (!slave)
        {
            bool announced = twc.dst == TWCFrame.broadcast && msg.type == TWCMessageType.SlaveLinkReady;
            bool snooped = _role != BusRole.active && _other_master && twc.dst == _other_master && msg.type == TWCMessageType.SlaveHeartbeat;
            if ((!announced && !snooped) || msg.sender == 0 || msg.sender == TWCFrame.broadcast)
                return;
            slave = discover(msg.sender);
        }
        if (TeslaTWCBinding binding = slave.binding.get)
            binding.heard();
        ubyte flags_before = slave.flags;
        TeslaTWCBinding.Push changed;

        if (twc.dst == TWCFrame.broadcast)
        {
            switch (msg.type)
            {
                case TWCMessageType.SlaveLinkReady:
                    // always refresh: with optimistic adoption this may arrive while we're
                    // already heartbeating (slave rebooted, or first contact after our boot)
                    slave.link_ready_at = cast(SysTime)p.creation_time;
                    slave.device_max_current = msg.max_current;
                    if (slave.target_current == ushort.max)
                        slave.target_current = slave.device_max_current;
                    changed |= TeslaTWCBinding.Push.link_ready;
                    break;
                case TWCMessageType.ChargeInfo:
                    slave.lifetime_energy = msg.lifetime_energy * 1000UL;
                    // ChargeInfo supplies a 500mA-resolution reading even before a heartbeat measures current.
                    if (!(slave.flags & Charger.measured_current_flag))
                    {
                        slave.current = msg.coarse_current;
                        changed |= TeslaTWCBinding.Push.current;
                    }
                    slave.total_power = 0;
                    foreach (i; 0 .. 3)
                    {
                        slave.voltage[i] = msg.voltage(i);
                        slave.power[i] = cast(ushort)(slave.voltage[i] * slave.current / 100);
                        slave.total_power += slave.power[i];
                    }
                    slave.flags |= 0x2;
                    changed |= TeslaTWCBinding.Push.charge_info;
                    break;
                case TWCMessageType.TWCSerialNumber:
                    version (SerialCheck)
                    {
                        if (!slave.serial_seen || slave.last_serial[] != msg.serial_number)
                        {
                            slave.serial_seen = true;
                            slave.last_serial[] = msg.serial_number;
                            log.info("charger '", slave.name, "' sent a new serial number: [ ", cast(const(void)[])msg.data, " ]");
                            break;
                        }
                    }
                    // a blank or garbled one is asked for again, and never replaces a good one
                    if (!msg.has_serial_number)
                        break;
                    slave.serial_number[] = msg.serial_number;
                    slave.flags |= 0x4;
                    changed |= TeslaTWCBinding.Push.serial;
                    break;
                case TWCMessageType.VIN1:
                case TWCMessageType.VIN2:
                case TWCMessageType.VIN3:
                    receive_vin(*slave, msg);
                    break;
                default:
                    break;
            }
        }
        // in standby, snooping the slaves' replies to the active master keeps the model fresh
        else if (msg.type == TWCMessageType.SlaveHeartbeat && (twc.dst == _id_on_bus || (_role != BusRole.active && twc.dst == _other_master)))
        {
            ushort accepted = msg.accepted_current;
            slave.set_state(msg.state, accepted);
            if (_role != BusRole.active && !slave.offered_current)
                slave.offered_current = accepted;
            slave.acknowledge(accepted, msg.measured_current);
            if (msg.has_accepted_current)
                changed |= TeslaTWCBinding.Push.accepted;
            if (msg.has_measured_current)
            {
                slave.flags |= Charger.measured_current_flag;
                changed |= TeslaTWCBinding.Push.current;
            }
            else
                slave.flags &= ~Charger.measured_current_flag;

            slave.flags |= 0x1;

            // Ready+0A also describes a sleeping car; confirm unplugging with VIN re-polls.
            if (msg.state == TWCState.Ready && accepted == 0)
            {
                if (slave.flags & 0xE0)
                {
                    if (!slave.verify_polls)
                        slave.verify_polls = 3;
                }
                else if (slave.flags & 0x10)
                    car_disconnected(*slave);
            }
            else
            {
                debug if ((slave.flags & 0x10) == 0)
                    writeDebug("Car connected to ", slave.name);

                slave.flags |= 0x10;
                slave.verify_polls = 0;
            }

            slave.unanswered = false;
            changed |= TeslaTWCBinding.Push.heartbeat;
        }

        rebalance();

        // the VIN and circuit follow the collected and connected bits, the charger state the rest
        if ((flags_before ^ slave.flags) & 0xF0)
            changed |= TeslaTWCBinding.Push.vehicle;
        if (changed)
            if (TeslaTWCBinding binding = slave.binding.get)
                binding.push_samples(*slave, changed);
    }

    static void receive_vin(ref Charger c, ref const TWCMessage msg)
    {
        uint part = msg.type == TWCMessageType.VIN3 ? 2 : msg.type - TWCMessageType.VIN1;
        bool present = msg.has_vin;
        const(char)[] text = msg.vin;
        char[] stored = c.vin[part * 7 .. part * 7 + text.length];

        if (part == 0 && c.verify_polls)
        {
            if (!present)
            {
                if (--c.verify_polls == 0)
                    car_disconnected(c);
                return;
            }
            c.verify_polls = 0;
            if (stored[] == text[])
                return;
            // a different car since we last looked; recollect the rest
            c.flags &= 0x1F;
            c.vin_attempts = 0;
        }

        stored[] = text[];
        if (present)
            c.flags |= 0x20 << part;
        else
        {
            ++c.vin_attempts;
            c.req_seq = 0;
        }
    }

    static void car_disconnected(ref Charger c)
    {
        debug writeDebug("Car disconnected from ", c.name);
        c.flags &= 0xF;
        c.vin[] = 0;
        c.vin_attempts = 0;
    }
}

unittest
{
    import urt.mem : alloc, free;

    static class TestInterface : BaseInterface
    {
        enum type_name = "twc-test-interface";
    nothrow @nogc:

        ~this() {}
        bool subscribed;

        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!TestInterface, id, flags);
        }

        override CompletionStatus startup() => CompletionStatus.complete;
        override int transmit(Packet* packet, MessageCallback callback = null, const(QueuePolicy)* queue_policy = null) { packet_free(packet); return 0; }
        override void on_subscribers_changed(bool any) { subscribed = any; }
        void start() { set_state(State.running); }
    }

    static class TestMaster : TeslaTWCMaster
    {
    nothrow @nogc:

        ~this() {}
        this(CID id) { super(id); }
        void start() { set_state(State.running); }
        void stop() { set_state_deferred(State.stopping); }
        override CompletionStatus shutdown() => CompletionStatus.complete;
    }

    TestInterface iface = Collection!TestInterface().alloc("twc-review-interface");
    Collection!TestInterface().add(iface);
    scope(exit)
    {
        iface.destroy();
        Collection!BaseInterface().update_all();
    }
    iface.start();
    assert(iface.running);

    TestMaster master = alloc!TestMaster(Collection!TeslaTWCMaster().allocate_id("twc-review-master"));
    Collection!TeslaTWCMaster().add(master);
    scope(exit)
    {
        master.destroy();
        Collection!TeslaTWCMaster().update_all();
    }
    master.iface = iface;
    assert(master.startup() == CompletionStatus.continue_);
    assert(iface.subscribed && master._subscribed);
    master._other_master = 42;
    master._other_master_heard = getTime();
    master.iface = null;
    assert(!iface.subscribed && !master._subscribed);
    assert(master._other_master == 0 && master._other_master_heard == MonoTime());
    master.tick(getTime());

    master._id_on_bus = 1;
    Duration first = master.listen_window;
    master._id_on_bus = 2;
    assert(master.listen_window - first == 400.msecs);

    TeslaTWCBinding binding = Collection!TeslaTWCBinding().alloc("twc-review-binding");
    Collection!TeslaTWCBinding().add(binding);
    scope(exit)
    {
        Collection!TeslaTWCBinding().remove(binding);
        free(binding);
    }
    binding.master = master;
    binding.slave_id = 123;
    TeslaTWCMaster.Charger* discovered = master.discover(123);
    assert(!discovered.binding);
    assert(master.adopt(123, binding) is discovered);
    TeslaTWCBinding duplicate = alloc!TeslaTWCBinding(CID(2));
    scope(exit) free(duplicate);
    assert(master.adopt(123, duplicate) is null);
    assert(discovered.binding.get is binding);
    master.detach(123, binding);

    binding.slave_id = 124;
    master._other_master = 42;
    master._role = TeslaTWCMaster.BusRole.listening;
    ubyte[15] message;
    message[0..2] = ushort(0xFDE0).nativeToBigEndian;
    message[2..4] = ushort(124).nativeToBigEndian;
    message[4..6] = ushort(42).nativeToBigEndian;
    message[6] = TWCState.Charging;
    message[7..9] = ushort(2000).nativeToBigEndian;
    message[9..11] = ushort(1500).nativeToBigEndian;
    StackPacket packet;
    ref TWCFrame frame = packet.init!TWCFrame(message[]);
    frame.src = 124;
    frame.dst = 42;
    master.incoming_packet(&packet.packet, iface, PacketDirection.incoming, null);
    discovered = master.find_charger(124);
    assert(discovered && discovered.current == 1500 && discovered.charge_current_target == 2000);
    assert(discovered.reserved_current == 2000);

    master.start();
    master.set_role(TeslaTWCMaster.BusRole.active);
    assert(master.has_agency);
    master.set_role(TeslaTWCMaster.BusRole.standby);
    assert(!master.has_agency);
    master.set_role(TeslaTWCMaster.BusRole.active);
    assert(master.has_agency);
    master.stop();
    assert(!master.has_agency);

    assert(master.max_current(Amps(3)).length);
    assert(master.max_current(Amps(-1)).length);
    assert(master.max_current(Amps(float.nan)).length);
    assert(master.max_current(Amps(1000)).length);
    assert(master.max_current(Amps(32)) is null);

    TeslaTWCBinding mirrored = Collection!TeslaTWCBinding().alloc("twc-review-mirror", cast(ObjectFlags)(ObjectFlags.dynamic | ObjectFlags.remote));
    Collection!TeslaTWCBinding().add(mirrored);
    scope(exit)
    {
        Collection!TeslaTWCBinding().remove(mirrored);
        free(mirrored);
    }
    mirrored.master = master;
    master.discover(125);
    assert(Collection!TeslaTWCBinding().get("twc_007d") is null);
    master.start();
    TeslaTWCBinding spawned = Collection!TeslaTWCBinding().get("twc_007d");
    assert(spawned && (spawned.flags & ObjectFlags.dynamic) && spawned.master is master && spawned.slave_id == 125);
    spawned.disabled = true;
    spawned.offline_timeout = 90.seconds;
    spawned.device = "twc-review-custom-device".make_string();
    master.find_charger(125).reserved_current = 1600;
    master.stop();
    assert(Collection!TeslaTWCBinding().get("twc_007d") is spawned);
    assert(Collection!TeslaTWCBinding().get("twc-review-binding") is binding);
    assert(Collection!TeslaTWCBinding().get("twc-review-mirror") is mirrored);
    assert(master.find_charger(125));
    master.start();
    assert(Collection!TeslaTWCBinding().get("twc_007d") is spawned);
    assert(spawned.disabled && spawned.offline_timeout == 90.seconds);
    assert(spawned.device == "twc-review-custom-device");
    assert(master.find_charger(125).reserved_current == 1600);
    master.restart();
    assert(Collection!TeslaTWCBinding().get("twc_007d") is spawned);
    master.start();
    master.disabled = true;
    assert(Collection!TeslaTWCBinding().get("twc_007d") is spawned);

    TestMaster other = alloc!TestMaster(Collection!TeslaTWCMaster().allocate_id("twc-review-other"));
    Collection!TeslaTWCMaster().add(other);
    other.discover(125);
    other.start();
    assert(Collection!TeslaTWCBinding().get("twc_007d1").slave_id == 125);
    assert(Collection!TeslaTWCBinding().get("twc_007d1").device == "twc_007d1");
    other.stop();
    binding.master = other;
    mirrored.master = other;
    other.destroy();
    assert(Collection!TeslaTWCBinding().get("twc_007d1") is null);
    assert(Collection!TeslaTWCBinding().get("twc-review-binding") is binding);
    assert(Collection!TeslaTWCBinding().get("twc-review-mirror") is mirrored);
    binding.master = master;
    mirrored.master = master;

    TestMaster unstarted = alloc!TestMaster(Collection!TeslaTWCMaster().allocate_id("twc-review-unstarted"));
    Collection!TeslaTWCMaster().add(unstarted);
    TeslaTWCBinding unstarted_binding = Collection!TeslaTWCBinding().alloc("twc-review-unstarted-binding", ObjectFlags.dynamic);
    Collection!TeslaTWCBinding().add(unstarted_binding);
    unstarted_binding.master = unstarted;
    unstarted.destroy();
    assert(Collection!TeslaTWCBinding().get("twc-review-unstarted-binding") is null);

    master.iface = iface;
    assert(Collection!TeslaTWCBinding().get("twc_007d") is null);
    assert(master._chargers.empty);
    assert(Collection!TeslaTWCBinding().get("twc-review-binding") is binding);
    assert(Collection!TeslaTWCBinding().get("twc-review-mirror") is mirrored);

    master._chargers.clear();
    foreach (id; [ushort(1), ushort(2)])
    {
        auto c = master.add_charger(id);
        c.device_max_current = 3200;
        c.flags = 1;
    }
    master.rebalance();
    assert(master._chargers[0].allocation == 1600 && master._chargers[1].allocation == 1600);
    master.set_cap(1, 1000);
    assert(master._chargers[0].allocation == 1000 && master._chargers[1].allocation == 2200);
    master.set_target_current(2, 1200);
    assert(master._chargers[0].allocation == 1000 && master._chargers[1].allocation == 1200);
    master.set_cap(1, 0);
    assert(master._chargers[0].allocation == 2000 && master._chargers[1].allocation == 1200);

    master._chargers[0].offered_current = 3200;
    master._chargers[0].reserved_current = 3200;
    master._chargers[0].charge_current_target = 3200;
    assert(master.next_offer(master._chargers[1]) == 0);
    assert(master.next_offer(master._chargers[0]) == 2000);
    master._chargers[0].offered_current = 2000;
    master._chargers[0].acknowledge(3200, 2000);
    assert(master.next_offer(master._chargers[1]) == 0);
    master._chargers[0].acknowledge(2000, 3000);
    assert(master.next_offer(master._chargers[1]) == 0);
    master._chargers[0].acknowledge(2000, 2000);
    assert(master.next_offer(master._chargers[1]) == 1200);

    master._chargers[1].offered_current = 1200;
    master._chargers[1].reserved_current = 1200;
    assert(master.max_current(Amps(10)) is null);
    assert(master._chargers[0].allocation == 500 && master._chargers[1].allocation == 500);

    master._chargers.clear();
    foreach (id; 1 .. 5)
    {
        auto c = master.add_charger(cast(ushort)id);
        c.device_max_current = 3200;
        c.flags = 1;
    }
    foreach (budget; [ushort(500), ushort(999), ushort(1000), ushort(1600), ushort(3200), ushort(65535)])
    {
        master._max_current = budget;
        master.rebalance();
        uint total;
        foreach (ref c; master._chargers)
        {
            assert(!c.allocation || c.allocation >= TeslaTWCMaster.Charger.min_current);
            assert(c.allocation <= c.demand);
            total += c.allocation;
        }
        assert(total <= budget);
    }
}

unittest
{
    import urt.mem : alloc;

    static final class TestInterface : BaseInterface
    {
        enum type_name = "twc-wire-test-interface";
    nothrow @nogc:

        ~this() {}
        ubyte[32] sent;
        size_t sent_length;
        ushort sent_to;
        bool refuse;

        this(CID id, ObjectFlags flags = ObjectFlags.none) { super(collection_type_info!TestInterface, id, flags); }
        void start() { set_state(State.running); }
        override CompletionStatus startup() => CompletionStatus.complete;
        override int transmit(Packet* packet, MessageCallback callback = null, const(QueuePolicy)* queue_policy = null)
        {
            sent_length = packet.length;
            sent[0 .. packet.length] = cast(const(ubyte)[])packet.data;
            sent_to = packet.hdr!TWCFrame.dst;
            packet_free(packet);
            return refuse ? -1 : 0;
        }
    }

    static final class TestMaster : TeslaTWCMaster
    {
    nothrow @nogc:

        ~this() {}
        TestInterface bus;

        this(CID id) { super(id); }
        void start() { set_state(State.running); }
        override CompletionStatus shutdown() => CompletionStatus.complete;

        bool sends(scope const(ubyte)[] expected, ushort to)
        {
            bus.sent_length = 0;
            take_turn();
            return bus.sent[0 .. bus.sent_length] == expected && bus.sent_to == to;
        }

        void receive(TWCMessageType type, scope const(ubyte)[] payload, ushort to = TWCFrame.broadcast)
        {
            ubyte[19] message = 0;
            message[0 .. 2] = (cast(ushort)type).nativeToBigEndian;
            message[2 .. 4] = ushort(0x1234).nativeToBigEndian;
            message[4 .. 4 + payload.length] = payload[];
            StackPacket packet;
            ref TWCFrame frame = packet.init!TWCFrame(message[]);
            frame.src = 0x1234;
            frame.dst = to;
            incoming_packet(&packet.packet, bus, PacketDirection.incoming, null);
        }

        void reply(TWCState state, ushort accepted = 0, ushort measured = 0)
        {
            ubyte[7] payload;
            payload[0 .. 2] = _id_on_bus.nativeToBigEndian;
            payload[2] = state;
            payload[3 .. 5] = accepted.nativeToBigEndian;
            payload[5 .. 7] = measured.nativeToBigEndian;
            receive(TWCMessageType.SlaveHeartbeat, payload[], _id_on_bus);
        }

        // a heartbeat, its reply, and the request which follows
        bool requests(TWCMessageType type, TWCState state, ushort accepted = 0, ushort measured = 0)
        {
            take_turn();
            if (bus.sent[0] != 0xFB || bus.sent[1] != 0xE0)
                return false;
            reply(state, accepted, measured);
            ubyte[15] expected = 0;
            expected[0 .. 2] = (cast(ushort)type).nativeToBigEndian;
            expected[2 .. 4] = _id_on_bus.nativeToBigEndian;
            expected[4 .. 6] = ushort(0x1234).nativeToBigEndian;
            return sends(expected[], 0x1234);
        }

        void receive_vin(TWCMessageType type, string text)
            => receive(type, cast(const(ubyte)[])text);

        void receive_serial(string text)
        {
            version (SerialCheck)
                receive(TWCMessageType.TWCSerialNumber, cast(const(ubyte)[])text);
            receive(TWCMessageType.TWCSerialNumber, cast(const(ubyte)[])text);
        }
    }

    TestInterface bus = Collection!TestInterface().alloc("twc-wire-test-interface");
    Collection!TestInterface().add(bus);
    bus.start();
    TestMaster master = alloc!TestMaster(Collection!TeslaTWCMaster().allocate_id("twc-wire-test-master"));
    Collection!TeslaTWCMaster().add(master);
    master.iface = bus;
    master.bus = bus;
    master.start();
    master._id_on_bus = 0x7701;
    master._sig = 0x5A;
    master._role = TeslaTWCMaster.BusRole.active;
    master._round_robin_index = -10;

    foreach (i; 0 .. 10)
    {
        ubyte[15] link_ready = [0xFC, 0xE1, 0x77, 0x01, 0x5A, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
        if (i >= 5)
            link_ready[0 .. 2] = ushort(0xFBE2).nativeToBigEndian;
        assert(master.sends(link_ready[], TWCFrame.broadcast));
    }
    assert(master.sends(null, TWCFrame.broadcast));

    with (TWCMessageType) with (TWCState)
    {
        master.add_charger(0x1234);
        TeslaTWCMaster.Charger* c = master.find_charger(0x1234);
        static immutable ubyte[3] announcement = [0x33, 0x0C, 0x80];
        master.receive(SlaveLinkReady, announcement[]);
        assert(c.device_max_current == 3200 && c.target_current == 3200);

        // heartbeats repeat until the charger answers
        ubyte[15] heartbeat = [0xFB, 0xE0, 0x77, 0x01, 0x12, 0x34, 0, 0, 0, 0, 0, 0, 0, 0, 0];
        foreach (_; 0 .. 25)
            assert(master.sends(heartbeat[], 0x1234));
        master.reply(Ready);
        assert(!c.unanswered && c.status == TeslaTWCMaster.ChargerState.idle);
        ubyte[15] request = heartbeat;
        request[1] = 0xEB;
        assert(master.sends(request[], 0x1234));

        // an offer counts only once it is sent, and is repeated until the charger accepts it
        heartbeat[6] = 0x05;
        heartbeat[7 .. 9] = ushort(3200).nativeToBigEndian;
        bus.refuse = true;
        assert(master.sends(heartbeat[], 0x1234));
        assert(c.offered_current == 0 && c.reserved_current == 0);
        bus.refuse = false;
        assert(master.sends(heartbeat[], 0x1234));
        assert(c.offered_current == 3200 && c.reserved_current == 3200);
        master.reply(StartingToCharge);
        assert(c.status == TeslaTWCMaster.ChargerState.stopped);
        master.take_turn();
        heartbeat[6] = 0x08;
        assert(master.sends(heartbeat[], 0x1234));
        master.reply(Charging, 1600, 1500);
        assert(c.status == TeslaTWCMaster.ChargerState.charging && c.current == 1500);
        c.req_seq = 0;
        heartbeat[6] = 0x09;
        assert(master.sends(heartbeat[], 0x1234));
        master.reply(Charging, 3200, 3100);
        master.take_turn();
        heartbeat[6 .. 9] = 0;
        assert(master.sends(heartbeat[], 0x1234));
        master.reply(Charging, 3200, 3100);

        // 31A was measured, so the coarse 15.5A is not used
        static immutable ubyte[11] charge_info = [0, 1, 0xE2, 0x40, 0, 240, 0, 241, 0, 242, 31];
        master.receive(ChargeInfo, charge_info[]);
        assert(c.lifetime_energy == 123_456_000 && c.voltage == [240, 241, 242]);
        assert(c.current == 3100 && c.power == [7440, 7471, 7502] && c.total_power == 22_413);

        // a lost reply is asked for again without holding up the charge info
        c.req_seq = 0;
        assert(master.requests(ReqChargeInfo, Charging, 3200, 3100));
        assert(master.requests(ReqTWCSerialNumber, Charging, 3200, 3100));
        master.receive_serial("A12B3456789");
        assert(c.serial_number == "A12B3456789");
        assert(master.requests(ReqVIN1, Charging, 3200, 3100));
        assert(master.requests(ReqVIN1, Charging, 3200, 3100));
        master.receive_vin(VIN1, "5YJ3E1E");
        assert(master.requests(ReqVIN2, Charging, 3200, 3100));
        master.receive_vin(VIN2, "A7KF000");
        assert(master.requests(ReqChargeInfo, Charging, 3200, 3100));
        assert(master.requests(ReqVIN3, Charging, 3200, 3100));
        master.receive_vin(VIN3, "001");
        assert(c.vin == "5YJ3E1EA7KF000001" && (c.flags & 0xF0) == 0xF0);
        assert(master.requests(ReqChargeInfo, Charging, 3200, 3100));
        assert(master.requests(ReqChargeInfo, Charging, 3200, 3100));

        // a sleeping car looks unplugged, but still answers with its VIN
        foreach (_; 0 .. 2)
        {
            assert(master.requests(ReqVIN1, Ready));
            master.receive_vin(VIN1, null);
        }
        assert(master.requests(ReqVIN1, Ready));
        master.receive_vin(VIN1, "5YJ3E1E");
        assert(!c.verify_polls && c.vin == "5YJ3E1EA7KF000001" && (c.flags & 0xF0) == 0xF0);

        // another car has taken its place
        assert(master.requests(ReqVIN1, Ready));
        master.receive_vin(VIN1, "7SAYGDE");
        assert((c.flags & 0xF0) == 0x30 && c.vin[0 .. 7] == "7SAYGDE");

        // three empty replies in a row, and it has gone
        foreach (i; 0 .. 3)
        {
            assert((c.flags & 0xF0) == 0x30);
            assert(master.requests(ReqVIN1, Ready));
            master.receive_vin(VIN1, null);
        }
        assert((c.flags & 0xF0) == 0 && c.vin[0] == 0);
        assert(master.requests(ReqChargeInfo, Ready));

        // a car which never gives its VIN is asked ten times
        c.req_seq = 0;
        foreach (_; 0 .. 10)
        {
            assert(master.requests(ReqChargeInfo, PluggedIn_DoNotCharge));
            assert(master.requests(ReqVIN1, PluggedIn_DoNotCharge));
            master.receive_vin(VIN1, null);
        }
        foreach (_; 0 .. 4)
            assert(master.requests(ReqChargeInfo, PluggedIn_DoNotCharge));

        // with every reply received, each request goes out once
        c.flags &= ~4;
        c.vin_attempts = 0;
        c.req_seq = 0;
        assert(master.requests(ReqChargeInfo, PluggedIn_DoNotCharge));
        assert(master.requests(ReqTWCSerialNumber, PluggedIn_DoNotCharge));
        master.receive_serial("A12B3456789");
        assert(master.requests(ReqVIN1, PluggedIn_DoNotCharge));
        master.receive_vin(VIN1, "5YJ3E1E");
        assert(master.requests(ReqVIN2, PluggedIn_DoNotCharge));
        master.receive_vin(VIN2, "A7KF000");
        assert(master.requests(ReqVIN3, PluggedIn_DoNotCharge));
        master.receive_vin(VIN3, "001");
        assert(c.vin == "5YJ3E1EA7KF000001");
        foreach (_; 0 .. 4)
            assert(master.requests(ReqChargeInfo, PluggedIn_DoNotCharge));

        // a bad serial number is asked for again, and a good one is kept
        static immutable ubyte[11] blank = 0;
        static immutable ubyte[11] garbled = ['A', '1', '2', 0xFF, 0x03, '4', '5', '6', '7', '8', '9'];
        c.flags &= ~4;
        c.serial_number[] = 0;
        c.req_seq = 0;
        assert(master.requests(ReqChargeInfo, PluggedIn_DoNotCharge));
        assert(master.requests(ReqTWCSerialNumber, PluggedIn_DoNotCharge));
        master.receive(TWCSerialNumber, blank[]);
        assert(!(c.flags & 4));
        assert(master.requests(ReqChargeInfo, PluggedIn_DoNotCharge));
        assert(master.requests(ReqTWCSerialNumber, PluggedIn_DoNotCharge));
        master.receive(TWCSerialNumber, garbled[]);
        assert(!(c.flags & 4) && c.serial_number[0] == 0);
        assert(master.requests(ReqChargeInfo, PluggedIn_DoNotCharge));
        assert(master.requests(ReqTWCSerialNumber, PluggedIn_DoNotCharge));
        master.receive_serial("A12B3456789");
        foreach (_; 0 .. 2)
            master.receive(TWCSerialNumber, blank[]);
        assert((c.flags & 4) && c.serial_number == "A12B3456789");
        foreach (_; 0 .. 2)
            assert(master.requests(ReqChargeInfo, PluggedIn_DoNotCharge));

        version (SerialCheck)
        {
            // one that looks right still has to come twice in a row
            static immutable string[4] replies = ["A12B3456780", "A12C3456780", "A12B3456780", "A12B3456780"];
            c.flags &= ~4;
            c.req_seq = 0;
            foreach (reply; replies)
            {
                assert(!(c.flags & 4) && c.serial_number == "A12B3456789");
                assert(master.requests(ReqChargeInfo, PluggedIn_DoNotCharge));
                assert(master.requests(ReqTWCSerialNumber, PluggedIn_DoNotCharge));
                master.receive(TWCSerialNumber, cast(const(ubyte)[])reply);
            }
            assert((c.flags & 4) && c.serial_number == "A12B3456780");

            // a new charger's first reply is logged whatever its bytes
            static void count_serials(void* context, scope ref const LogMessage message)
            {
                if (message.message.contains("sent a new serial number"))
                    ++*cast(uint*)context;
            }
            static immutable string[3] junk = ["???????????", "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF", "\0\0\0\0\0\0\0\0\0\0\0"];
            uint logged;
            LogSinkHandle sink = register_log_sink(&count_serials, &logged);
            foreach (text; junk)
            {
                master._chargers.clear();
                c = master.add_charger(0x1234);
                logged = 0;
                foreach (_; 0 .. 2)
                    master.receive(TWCSerialNumber, cast(const(ubyte)[])text);
                assert(logged == 1 && !(c.flags & 4));
            }
            unregister_log_sink(sink);

            // the second query waits for the VIN to be collected
            static immutable TWCMessageType[7] sweep = [ReqChargeInfo, ReqTWCSerialNumber, ReqVIN1, ReqVIN2, ReqVIN3, ReqChargeInfo, ReqTWCSerialNumber];
            static immutable string[7] answers = [null, "A12B3456789", "5YJ3E1E", "A7KF000", "001", null, "A12B3456789"];
            static immutable TWCMessageType[7] kinds = [ChargeInfo, TWCSerialNumber, VIN1, VIN2, VIN3, ChargeInfo, TWCSerialNumber];
            foreach (i, request_type; sweep)
            {
                assert(!(c.flags & 4));
                assert(master.requests(request_type, PluggedIn_DoNotCharge));
                master.receive(kinds[i], cast(const(ubyte)[])answers[i]);
            }
            assert((c.flags & 4) && c.serial_number == "A12B3456789" && c.vin == "5YJ3E1EA7KF000001");
            foreach (_; 0 .. 4)
                assert(master.requests(ReqChargeInfo, PluggedIn_DoNotCharge));
        }
    }

    master.destroy();
    Collection!TeslaTWCMaster().update_all();
    bus.destroy();
    Collection!BaseInterface().update_all();
}
