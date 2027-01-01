
// Appended unchanged to master.d in both versions. Everything goes through the real interface as
// raw escaped bytes, and every frame sent is recorded whole.
unittest
{
    import urt.io : writeln;
    import urt.mem : alloc, free;
    import urt.mem.pagepool : Page, page_free;

    static final class TraceStream : Stream
    {
        enum type_name = "twc-trace-stream";
    nothrow @nogc:

        ~this() {}
        ubyte[80] output;
        size_t output_length;
        uint frames;

        this(CID id, ObjectFlags flags = ObjectFlags.none) { super(collection_type_info!TraceStream, id, flags); }
        void start() { _state = State.running; }
        override size_t tx_request() const => 1024;

    protected:
        override void queue_tx_page(Page* page)
        {
            ++frames;
            output_length = page.length;
            output[0 .. page.length] = cast(const(ubyte)[])page.data;
            page_free(page);
        }
    }

    static class TraceMaster : TeslaTWCMaster
    {
    nothrow @nogc:

        ~this() {}
        this(CID id) { super(id); }
        void start() { set_state(State.running); }
        override CompletionStatus shutdown() => CompletionStatus.complete;
    }

    enum Lose : ubyte { nothing, reply, damage }

    static struct Car
    {
        ushort id;
        ushort max;
        ubyte state;
        ushort accepted;
        ushort measured;
        bool vin_known;
        bool silent;
        ubyte car;
        uint lose_vin;      // bit n: lose the next reply to VINn
        bool blank_serial;  // send the next serial number blank
    }

    static struct Trace
    {
    nothrow @nogc:
        TraceStream stream;
        TraceMaster master;
        MonoTime now;
        string scenario;
        uint step_number;
        uint random = 1;
        uint feed_count;
        Car[3] cars;
        size_t car_count;
        char[1400] line;
        size_t length;

        void text(const(char)[] s) { line[length .. length + s.length] = s[]; length += s.length; }
        void number(ulong n)
        {
            char[20] digits;
            size_t i = digits.length;
            do
            {
                digits[--i] = cast(char)('0' + n % 10);
                n /= 10;
            }
            while (n);
            text(digits[i .. $]);
        }
        void hex(const(void)[] data)
        {
            foreach (b; cast(const(ubyte)[])data)
            {
                line[length++] = "0123456789abcdef"[b >> 4];
                line[length++] = "0123456789abcdef"[b & 15];
            }
        }
        void field(const(char)[] name, ulong n) { text(" "); text(name); text("="); number(n); }

        uint next(uint range)
        {
            random ^= random << 13;
            random ^= random >> 17;
            random ^= random << 5;
            return random % range;
        }

        void begin(string name)
        {
            scenario = name;
            step_number = 0;
            feed_count = 0;
            car_count = 0;
            master._chargers.clear();
            master._role = TeslaTWCMaster.BusRole.active;
            master._id_on_bus = 0x7701;
            master._sig = 0xC0;
            master._other_master = 0;
            master._other_master_heard = MonoTime();
            master._max_current = 3200;
            master._round_robin_index = 0;
            now = getTime();
        }

        void add(ushort id, ushort max, ubyte state, bool vin_known)
        {
            cars[car_count++] = Car(id, max, state, 0, 0, vin_known);
            master.add_charger(id);
            announce(cars[car_count - 1]);
        }

        void announce(ref const Car car)
        {
            ubyte[15] m = 0;
            m[0 .. 2] = ushort(0xFDE2).nativeToBigEndian;
            m[2 .. 4] = car.id.nativeToBigEndian;
            m[4] = 0xDB;
            m[5 .. 7] = car.max.nativeToBigEndian;
            feed(m[]);
        }

        // escape, then deliver in pieces of changing size
        void feed(const(ubyte)[] m, bool damage = false)
        {
            ubyte[80] wire;
            size_t n;
            void put(ubyte b)
            {
                if (b == 0xC0 || b == 0xDB)
                {
                    wire[n++] = 0xDB;
                    wire[n++] = b == 0xC0 ? 0xDC : 0xDD;
                }
                else
                    wire[n++] = b;
            }
            ubyte checksum = 0;
            wire[n++] = 0xC0;
            foreach (i, b; m)
            {
                put(b);
                if (i)
                    checksum += b;
            }
            put(checksum);
            wire[n++] = 0xC0;
            wire[n++] = 0xFC;
            if (damage)
                wire[1 + next(cast(uint)n - 3)] ^= 1 << next(8);

            RecvHandler handler = stream.rx_handler();
            assert(handler);
            size_t piece = 1 + feed_count++ % 7;
            for (size_t i = 0; i < n; i += piece)
                handler(stream, wire[i .. min(i + piece, n)], getTime());
        }

        void step(Lose lose = Lose.nothing)
        {
            stream.output_length = 0;
            stream.frames = 0;
            now += 100.msecs;
            master.tick(now);
            assert(stream.frames <= 1);

            length = 0;
            text("TRACE ");
            text(scenario);
            text(" ");
            number(step_number++);
            text(" tx=");
            hex(stream.output[0 .. stream.output_length]);
            if (stream.output_length)
                answer(lose);

            foreach (ref c; master._chargers)
            {
                text(" | id=");
                ubyte[2] id = c.id.nativeToBigEndian;
                hex(id[]);
                field("offered", c.offered_current);
                field("reserved", c.reserved_current);
                field("accepted", c.charge_current_target);
                field("current", c.current);
                field("allocation", c.allocation);
                field("target", c.target_current);
                field("max", c.device_max_current);
                field("power", c.total_power);
                field("flags", c.flags);
                field("attempts", c.vin_attempts);
                field("state", c.state);
                static if (is(typeof(c.voltage1)))
                {
                    ushort[3] voltage = [c.voltage1, c.voltage2, c.voltage3];
                    ushort[3] power = [c.power1, c.power2, c.power3];
                    ulong energy = c.lifetime_energy * 1000UL;
                    TeslaTWCMaster.ChargerState status = c.charger_state();
                }
                else
                {
                    ushort[3] voltage = c.voltage;
                    ushort[3] power = c.power;
                    ulong energy = c.lifetime_energy;
                    TeslaTWCMaster.ChargerState status = c.status;
                }
                foreach (i; 0 .. 3)
                {
                    field("v", voltage[i]);
                    field("p", power[i]);
                }
                field("energy", energy);
                // the old code derives a state before the first heartbeat; nothing uses it until then
                if (c.flags & 1)
                    field("status", status);
                // as published: a VIN only once it is complete
                text(" serial=");
                if (c.flags & 4)
                    hex(c.serial_number[]);
                text(" vin=");
                if ((c.flags & 0xF0) == 0xF0)
                    hex(c.vin[]);
            }
            writeln(line[0 .. length]);
        }

        void run(uint steps)
        {
            foreach (_; 0 .. steps)
                step();
        }

        void answer(Lose lose)
        {
            ubyte[32] m = 0;
            size_t n;
            bool escaped;
            foreach (b; stream.output[1 .. stream.output_length - 2])
            {
                if (escaped)
                    m[n++] = b == 0xDC ? 0xC0 : 0xDB;
                else if (b != 0xDB)
                    m[n++] = b;
                escaped = !escaped && b == 0xDB;
            }
            assert(n == 16);

            ushort command = m[0 .. 2].bigEndianToNative!ushort;
            if (command == 0xFCE1 || command == 0xFBE2)
                return;
            ushort receiver = m[4 .. 6].bigEndianToNative!ushort;
            Car* car;
            foreach (ref c; cars[0 .. car_count])
                if (c.id == receiver)
                    car = &c;
            // even a silent car gives its VIN: losing that is the intended difference
            if (!car || (car.silent && command < 0xFBEE))
                return;

            ubyte[19] r = 0;
            r[2 .. 4] = car.id.nativeToBigEndian;
            size_t size = 19;
            uint vin_part;
            switch (command)
            {
                case 0xFBE0:
                    size = 15;
                    r[0 .. 2] = ushort(0xFDE0).nativeToBigEndian;
                    r[4 .. 6] = m[2 .. 4];
                    if ((m[6] == 5 || m[6] == 8 || m[6] == 9) && car.state != TWCState.Ready)
                    {
                        car.accepted = m[7 .. 9].bigEndianToNative!ushort;
                        if (car.state == TWCState.StartingToCharge)
                            car.state = TWCState.Charging;
                    }
                    bool charging = car.state == 1 || car.state == 6 || car.state == 7 || car.state == 9 || car.state == 10;
                    car.measured = charging && car.accepted > 100 ? cast(ushort)(car.accepted - 88) : 0;
                    r[6] = car.state;
                    r[7 .. 9] = car.accepted.nativeToBigEndian;
                    r[9 .. 11] = car.measured.nativeToBigEndian;
                    break;
                case 0xFBEB:
                    r[0 .. 2] = ushort(0xFDEB).nativeToBigEndian;
                    r[4 .. 8] = (0x0001DBC0 + step_number).nativeToBigEndian;
                    r[8 .. 10] = ushort(219).nativeToBigEndian;
                    r[10 .. 12] = ushort(240).nativeToBigEndian;
                    r[12 .. 14] = ushort(192).nativeToBigEndian;
                    r[14] = cast(ubyte)(car.measured / 50);
                    break;
                case 0xFBED:
                    r[0 .. 2] = ushort(0xFDED).nativeToBigEndian;
                    if (!car.blank_serial)
                    {
                        r[4 .. 15] = cast(const(ubyte)[])"A17K0012345";
                        r[14] = cast(ubyte)('0' + (car.id & 7));
                    }
                    car.blank_serial = false;
                    break;
                case 0xFBEE: vin_part = 1; break;
                case 0xFBEF: vin_part = 2; break;
                case 0xFBF1: vin_part = 3; break;
                default:
                    assert(false, "unexpected command");
            }
            if (vin_part)
            {
                static immutable ubyte[3] codes = [0xEE, 0xEF, 0xF1];
                static immutable char[17][2] vins = ["5YJ3E1EA7KF000001", "7SAYGDEE2PA000002"];
                r[0] = 0xFD;
                r[1] = codes[vin_part - 1];
                size_t start = (vin_part - 1) * 7;
                size_t count = vin_part == 3 ? 3 : 7;
                if (car.vin_known)
                    r[4 .. 4 + count] = cast(const(ubyte)[])vins[car.car][start .. start + count];
                if (car.lose_vin & (1 << vin_part))
                {
                    car.lose_vin &= ~(1 << vin_part);
                    text(" lost-vin");
                    return;
                }
                // losing these is the intended difference, so only the named scenarios do it
                lose = Lose.nothing;
            }
            if (lose == Lose.reply)
            {
                text(" lost");
                return;
            }
            if (lose == Lose.damage)
                text(" damaged");
            feed(r[0 .. size], lose == Lose.damage);
        }
    }

    TraceStream stream = Collection!TraceStream().alloc("twc-trace-stream");
    Collection!TraceStream().add(stream);
    stream.start();
    TeslaInterface iface = Collection!TeslaInterface().alloc("twc-trace-interface");
    iface.stream = stream;
    Collection!TeslaInterface().add(iface);
    foreach (_; 0 .. 4)
        Collection!BaseInterface().update_all();
    assert(iface.running && iface.status.link_status == LinkStatus.up);

    TraceMaster master = alloc!TraceMaster(Collection!TeslaTWCMaster().allocate_id("twc-trace-master"));
    Collection!TeslaTWCMaster().add(master);
    master.iface = iface;
    assert(master.startup() == CompletionStatus.continue_ && master._subscribed);
    master.start();
    assert(master.running);

    Trace* t = alloc!Trace();
    t.stream = stream;
    t.master = master;

    enum ushort a = 0x1234;
    enum ushort b = 0xC0DB;
    with (TWCState)
    {
        t.begin("startup");
        t.add(a, 3200, Ready, false);
        master._round_robin_index = -10;
        t.run(40);

        t.begin("sweep");
        t.add(a, 3200, StartingToCharge, true);
        t.run(60);

        t.begin("two-chargers");
        t.add(a, 3200, StartingToCharge, true);
        t.add(b, 1600, PluggedIn_DoNotCharge, true);
        t.run(80);
        t.cars[1].state = StartingToCharge;
        t.run(80);
        static immutable ushort[6] limits = [2000, 1200, 900, 1001, 4800, 3200];
        foreach (limit; limits)
        {
            master._max_current = limit;
            master.rebalance();
            t.run(40);
        }
        static immutable ushort[4] targets = [600, 1300, 0, 3200];
        foreach (i, target; targets)
        {
            master._chargers[i & 1].target_current = target;
            master.rebalance();
            t.run(40);
        }
        master._chargers[0].specified_max_current = 800;
        master.rebalance();
        t.run(40);
        master._chargers[0].specified_max_current = 0;
        master.rebalance();
        t.run(40);

        t.begin("sleep-unplug-swap");
        t.add(a, 3200, StartingToCharge, true);
        t.run(60);
        t.cars[0].state = Ready;        // asleep, still answers with its VIN
        t.cars[0].accepted = 0;
        t.run(60);
        t.cars[0].state = Charging;
        t.run(40);
        t.cars[0].state = Ready;        // another car
        t.cars[0].accepted = 0;
        t.cars[0].car = 1;
        t.run(60);
        t.cars[0].vin_known = false;    // gone
        t.run(60);
        t.cars[0].vin_known = true;     // back
        t.cars[0].state = StartingToCharge;
        t.run(60);

        t.begin("silent");
        t.add(a, 3200, PluggedIn_DoNotCharge, true);
        t.cars[0].silent = true;
        t.run(70);
        t.cars[0].silent = false;
        t.run(60);
        t.cars[0].silent = true;
        t.run(30);
        t.cars[0].silent = false;
        t.announce(t.cars[0]);
        t.run(30);

        t.begin("no-vin");
        t.add(a, 3200, PluggedIn_DoNotCharge, false);
        t.run(150);

        t.begin("other-master");
        t.add(a, 3200, StartingToCharge, true);
        t.run(20);
        ubyte[15] offer = [0xFB, 0xE0, 0x42, 0x42, 0x12, 0x34, 0x09, 0x04, 0xC0, 0, 0, 0, 0, 0, 0];
        t.feed(offer[]);
        t.run(5);
        ubyte[15] snooped = [0xFD, 0xE0, 0x12, 0x34, 0x42, 0x42, 0x01, 0x04, 0xC0, 0x04, 0x4C, 0, 0, 0, 0];
        t.feed(snooped[]);
        t.run(5);
        t.now += 3600.seconds;
        t.run(60);

        static immutable string[8] names = ["random-1", "random-2", "random-3", "random-4", "random-5", "random-6", "random-7", "random-8"];
        foreach (i, name; names)
        {
            t.random = 0x9E3779B9 * cast(uint)(i + 1);
            t.begin(name);
            t.add(a, 3200, StartingToCharge, true);
            t.add(b, 1600, Ready, false);
            t.add(0x00DC, 4000, PluggedIn_DoNotCharge, true);
            foreach (_; 0 .. 2500)
            {
                Car* car = &t.cars[t.next(3)];
                switch (t.next(60))
                {
                    case 0: .. case 3:
                        car.state = cast(ubyte)t.next(16);
                        if (car.state == Ready && t.next(2))
                            car.accepted = 0;
                        break;
                    case 4:
                        car.state = Ready;
                        car.accepted = 0;
                        car.vin_known = false;
                        break;
                    case 5:
                        car.state = StartingToCharge;
                        car.vin_known = true;
                        car.car = cast(ubyte)t.next(2);
                        break;
                    case 6:
                        master._max_current = cast(ushort)(500 + t.next(6000));
                        master.rebalance();
                        break;
                    case 7:
                        master._chargers[t.next(3)].target_current = cast(ushort)t.next(4000);
                        master.rebalance();
                        break;
                    case 8:
                        master._chargers[t.next(3)].specified_max_current = cast(ushort)(t.next(2) ? t.next(4000) : 0);
                        master.rebalance();
                        break;
                    case 9:
                        t.announce(*car);
                        break;
                    case 10:
                        car.silent = !car.silent;
                        break;
                    default:
                        break;
                }
                uint luck = t.next(12);
                t.step(luck == 0 ? Lose.reply : luck == 1 ? Lose.damage : Lose.nothing);
            }
        }

        // the two intended differences
        static immutable string[3] lost = ["lost-vin-1", "lost-vin-2", "lost-vin-3"];
        foreach (i, name; lost)
        {
            t.begin(name);
            t.add(a, 3200, PluggedIn_DoNotCharge, true);
            t.cars[0].lose_vin = 2 << i;
            t.run(200);
        }
        t.begin("quick-replug");
        t.add(a, 3200, PluggedIn_DoNotCharge, true);
        t.run(40);
        t.cars[0].state = Ready;
        t.cars[0].accepted = 0;
        t.cars[0].vin_known = false;
        while (master._chargers[0].flags & 0x10)
            t.step();
        t.cars[0].state = PluggedIn_DoNotCharge;
        t.cars[0].vin_known = true;
        t.run(150);
        t.begin("blank-serial");
        t.add(a, 3200, PluggedIn_DoNotCharge, true);
        t.cars[0].blank_serial = true;
        t.run(200);
    }
    writeln("TRACE end 0");
    free(t);

    master.iface = null;
    master.destroy();
    Collection!TeslaTWCMaster().update_all();
    iface.destroy();
    Collection!BaseInterface().update_all();
    stream.destroy();
    Collection!Stream().update_all();
}
