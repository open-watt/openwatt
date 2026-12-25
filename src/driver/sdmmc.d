module driver.sdmmc;

version (sdmmc):

import urt.async : Promise, async, fibre_sleep = sleep, free_promise;
import urt.atomic;
import urt.driver.sdmmc;
import urt.mem : MemFlags, alloc, free;
import urt.mem.temp : tconcat;
import urt.result : StringResult;
import urt.string : String, make_string;
import urt.time;

import manager;
import manager.collection;
import manager.console;
import manager.plugin;

import driver.block;

nothrow @nogc:


// The card need not be present.
bool find_card_region(const(char)[] name, out BlockSource source)
{
    foreach (card; Collection!SDCard().values)
    {
        if (card.is_remote)
            continue;
        const(char)[] base = card.name[];
        ubyte partition;
        if (name.length == base.length + 2 && name[base.length] == 'p' && name[$ - 1] >= '1' && name[$ - 1] <= '4')
            partition = cast(ubyte)(name[$ - 1] - '0');
        else if (name.length != base.length)
            continue;
        if (name[0 .. base.length] != base || card._port >= num_sdmmc)
            continue;
        source = BlockSource(&_slots[card._port], &card_ops, partition);
        return true;
    }
    return false;
}

final class SDCard : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("port", port),
                                 Prop!("bus-width", bus_width),
                                 Prop!("clk-gpio", clk_gpio),
                                 Prop!("cmd-gpio", cmd_gpio),
                                 Prop!("d0-gpio", d0_gpio),
                                 Prop!("d1-gpio", d1_gpio),
                                 Prop!("d2-gpio", d2_gpio),
                                 Prop!("d3-gpio", d3_gpio),
                                 Prop!("cd-gpio", cd_gpio),
                                 Prop!("sectors", sectors, "status", "d"),
                                 Prop!("regions", regions, "status", "d"));
nothrow @nogc:

    ~this() {}

    enum type_name = "sdmmc";
    enum path = "/driver/sdmmc";
    enum collection_id = CollectionType.sdmmc;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!SDCard, id, flags);
        _config.bus_width = SdmmcBusWidth.four;
    }

    ubyte port() const pure
        => _next_port;

    StringResult port(ubyte value)
    {
        if (value >= sdmmc_count())
            return StringResult("no such SD/MMC host");
        if (value != _next_port)
        {
            _next_port = value;
            if (_slot is null)
                _port = value;
            restart();
        }
        mark_set!(typeof(this), "port")();
        return StringResult.success;
    }

    ubyte bus_width() const pure
        => _config.bus_width;

    StringResult bus_width(ubyte value)
    {
        if (value != 1 && value != 4)
            return StringResult("bus width must be 1 or 4");
        _config.bus_width = cast(SdmmcBusWidth)value;
        mark_set!(typeof(this), "bus-width")();
        restart();
        return StringResult.success;
    }

    ubyte clk_gpio() const pure => _config.clk_gpio;
    void clk_gpio(ubyte value) { set_gpio!"clk-gpio"(_config.clk_gpio, value); }

    ubyte cmd_gpio() const pure => _config.cmd_gpio;
    void cmd_gpio(ubyte value) { set_gpio!"cmd-gpio"(_config.cmd_gpio, value); }

    ubyte d0_gpio() const pure => _config.data_gpio[0];
    void d0_gpio(ubyte value) { set_gpio!"d0-gpio"(_config.data_gpio[0], value); }

    ubyte d1_gpio() const pure => _config.data_gpio[1];
    void d1_gpio(ubyte value) { set_gpio!"d1-gpio"(_config.data_gpio[1], value); }

    ubyte d2_gpio() const pure => _config.data_gpio[2];
    void d2_gpio(ubyte value) { set_gpio!"d2-gpio"(_config.data_gpio[2], value); }

    ubyte d3_gpio() const pure => _config.data_gpio[3];
    void d3_gpio(ubyte value) { set_gpio!"d3-gpio"(_config.data_gpio[3], value); }

    ubyte cd_gpio() const pure => _config.cd_gpio;
    void cd_gpio(ubyte value) { set_gpio!"cd-gpio"(_config.cd_gpio, value); }

    uint sectors() const pure
        => _slot && running ? _slot.capacity : 0;

    String regions() const pure
        => _regions;

protected:

    override bool validate() const
        => _port < sdmmc_count();

    override const(char)[] status_detail() const pure
        => _state == State.starting ? _waiting_for : null;

    override CompletionStatus startup()
    {
        if (_identify)
        {
            if (!_identify.finished)
                return CompletionStatus.continue_;
            Identified result = _identify.result;
            free_promise(_identify);
            if (result == Identified.ready)
                return publish();
            wait_for(result == Identified.no_card ? "No card" : result == Identified.unsupported ? "Unsupported card" : "Card error");
            _next_probe = getTime() + probe_interval;
            if (result != Identified.failed)
                return CompletionStatus.continue_;
            // A jammed controller fails every command until the host is reopened.
            _slot.close();
            return open_host();
        }

        if (!_slot)
        {
            CardSlot* slot = &_slots[_port];
            if (slot.owner !is null)
            {
                _fail_reason = "Port in use";
                return CompletionStatus.error;
            }
            if (!slot.try_claim())
                return CompletionStatus.continue_;
            slot.owner = cast(void*)this;
            _slot = slot;
            _claimed = true;
            if (open_host() == CompletionStatus.error)
                return CompletionStatus.error;
        }
        else if (getTime() < _next_probe)
            return CompletionStatus.continue_;

        if (_slot.absent)
        {
            wait_for("No card");
            return CompletionStatus.continue_;
        }
        _identify = async(&identify, _slot, _config.bus_width);
        return _identify.finished ? startup() : CompletionStatus.continue_;
    }

    override CompletionStatus shutdown()
    {
        if (_identify)
        {
            if (!_identify.finished)
                return CompletionStatus.continue_;
            free_promise(_identify);
        }
        if (_slot)
        {
            _slot.withdraw();
            // A failed probe leaves its command with the host until the host times it out.
            if (!_claimed && !_slot.try_claim())
                return CompletionStatus.continue_;
            _claimed = true;
            if (_slot.operation.is_pending)
                return CompletionStatus.continue_;
            _slot.close();
            _slot.owner = null;
            _slot.release();
            _slot = null;
        }
        _claimed = false;
        _polling = false;
        _missed = 0;
        _waiting_for = null;
        _regions = String();
        _next_probe = MonoTime();
        _port = _next_port;
        return CompletionStatus.complete;
    }

    override void online()
    {
        mark_status();
        if (!is_remote)
            g_app.schedule(getTime() + probe_interval, &probe);
    }

    override void offline()
    {
        g_app.cancel(&probe);
        mark_status();
    }

private:
    enum missed_limit = 3;
    enum Duration probe_interval = 1.seconds;
    enum Duration retry_interval = 10.msecs;

    SdmmcHostConfig _config;
    CardSlot* _slot;
    Promise!Identified* _identify;
    MonoTime _next_probe;
    const(char)[] _waiting_for;
    String _regions;
    ubyte _port;
    ubyte _next_port;
    ubyte _missed;
    bool _claimed;
    bool _polling;

    void mark_status()
    {
        mark_set!(typeof(this), "sectors")();
        mark_set!(typeof(this), "regions")();
    }

    void set_gpio(string prop)(ref ubyte gpio, ubyte value)
    {
        gpio = value;
        mark_set!(typeof(this), prop)();
        restart();
    }

    CompletionStatus open_host()
    {
        if (_slot.open(_port, _config))
            return CompletionStatus.continue_;
        _fail_reason = "Host failed to open";
        return CompletionStatus.error;
    }

    void wait_for(const(char)[] what)
    {
        if (_waiting_for == what)
            return;
        _waiting_for = what;
        write_status();
    }

    void lost()
    {
        log.notice("card removed or not responding");
        restart();
    }

    void changed()
    {
        if (_slot && running && (!_slot.current || _slot.absent))
            lost();
    }

    // A host that cannot signal a change has the card asked for its status instead.
    void probe(MonoTime)
    {
        changed();
        if (!running)
            return;
        Duration next = probe_interval;
        if (_polling)
        {
            if (_slot.operation.is_done)
            {
                immutable answered = _slot.operation.error == SdmmcError.none;
                _polling = _claimed = false;
                _slot.release();
                _missed = answered ? 0 : cast(ubyte)(_missed + 1);
                if (_missed == missed_limit)
                    return lost();
            }
            if (_polling || _missed)
                next = retry_interval;
        }
        else if (!_slot.watched && _slot.try_claim())
        {
            _polling = _claimed = _slot.begin(13, _slot.rca, SdmmcResponse.r1);
            if (!_polling)
            {
                _slot.release();
                if (++_missed == missed_limit)
                    return lost();
            }
            next = retry_interval;
        }
        g_app.schedule(getTime() + next, &probe);
    }

    CompletionStatus publish()
    {
        const(char)[] text;
        foreach (i, ref extent; _slot.extents)
            if (extent.count)
                text = i ? tconcat(text, text.length ? "," : "", name[], 'p', i) : name[];
        _regions = text.make_string();
        _slot.publish();
        _claimed = false;
        _slot.release();
        log.info(_slot.capacity / 2048, " MB card, regions: ", _regions);
        return CompletionStatus.complete;
    }
}

struct SDCardModule
{
    mixin DeclareStaticModule!"driver.sdmmc";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_collection!SDCard();
        _changed = register_doorbell(&card_change, EventPriority.bulk);
    }

    static void update()
    {
        Collection!SDCard().update_all();
    }

private:
    static void card_change(MonoTime)
    {
        foreach (card; Collection!SDCard().values)
            card.changed();
    }
}


private:

enum Identified : ubyte
{
    no_card,
    unsupported,
    failed,
    ready,
}

enum uint transfer_sectors = 128;
enum uint r1_errors = 0xFDF98000;

// The ESP DMA only reaches internal RAM, which an aligned caller buffer may not be in.
version (Espressif)
{
    enum always_bounce = true;
    enum uint bounce_sectors = 8;
}
else
{
    enum always_bounce = false;
    enum uint bounce_sectors = 32;
}

version (unittest)
    __gshared FakeCard* _fake;

// The claim serialises the host between the owning object and whichever context runs block I/O.
struct CardSlot
{
nothrow @nogc:
    SdmmcHost host;
    SdmmcOperation operation;
    BlockExtent[5] extents;
    void* owner;
    Pause pause;
    ubyte[] bounce;
    uint[4] response;
    SdmmcError error;
    uint capacity;
    uint rca;
    uint generation;
    bool by_sector;
    bool read_only;
    bool watched;

    bool absent() const
        => sdmmc_card_detect(host) == SdmmcCardDetect.absent;

    bool try_claim()
        => cas(&_claim, 0u, 1u);

    void release()
        => atomicStore!(MemoryOrder.release)(_claim, 0u);

    uint current()
        => atomicLoad!(MemoryOrder.acquire)(_live);

    bool present(uint wanted)
        => wanted && current == wanted;

    void withdraw()
        => atomicStore!(MemoryOrder.release)(_live, 0u);

    void publish()
    {
        if (++generation == 0)
            ++generation;
        foreach (ref extent; extents)
        {
            extent.generation = generation;
            extent.read_only = read_only;
        }
        atomicStore!(MemoryOrder.release)(_live, generation);
    }

    bool enter(uint wanted, Pause pause)
    {
        while (present(wanted))
        {
            if (try_claim())
            {
                this.pause = pause;
                if (present(wanted))
                    return true;
                release();
                return false;
            }
            pause();
        }
        return false;
    }

    // A host that cannot signal a card change is polled.
    bool open(ubyte port, ref SdmmcHostConfig config)
    {
        bounce = cast(ubyte[])alloc(bounce_sectors * sector_size, sdmmc_buffer_alignment < 8 ? 8 : sdmmc_buffer_alignment, MemFlags.dma);
        if (!bounce.length)
            return false;
        config.on_card_change = &card_changed;
        watched = !!sdmmc_open(host, port, config);
        config.on_card_change = null;
        return watched || sdmmc_open(host, port, config);
    }

    void close()
    {
        sdmmc_close(host);
        if (bounce.length)
            free(bounce);
        bounce = null;
        extents[] = BlockExtent();
    }

    bool begin(ubyte index, uint argument, SdmmcResponse kind, void[] data = null, bool writing = false)
    {
        SdmmcCommand command;
        command.index = index;
        command.argument = argument;
        command.response = kind;
        if (data.length)
        {
            command.block_size = sector_size;
            if (writing)
                command.write_data = data;
            else
                command.read_data = data;
        }
        version (unittest)
            if (_fake)
            {
                error = _fake.execute(command, response);
                return false;
            }
        operation.reset();
        error = SdmmcError.bus;
        return !!sdmmc_submit(host, operation, command);
    }

    // The buffer stays with the host until it completes, so a wait never gives up.
    bool run(ubyte index, uint argument, SdmmcResponse kind, void[] data = null, bool writing = false)
    {
        if (begin(index, argument, kind, data, writing))
        {
            immutable spin_until = getTime() + 500.usecs;
            while (!operation.is_done)
                if (getTime() >= spin_until)
                    pause();
            response = operation.response;
            error = operation.error;
        }
        return error == SdmmcError.none;
    }

    bool accept(ubyte index, uint argument, SdmmcResponse kind = SdmmcResponse.r1, void[] data = null, bool writing = false)
        => run(index, argument, kind, data, writing) && !(response[0] & r1_errors);

    // A write is only finished once the card has left its programming state, and reports its last errors here.
    bool settle(bool strict = true)
    {
        immutable started = getTime();
        for (;;)
        {
            immutable waited = getTime() - started;
            if (!run(13, rca, SdmmcResponse.r1) || (strict && (response[0] & r1_errors)))
                return false;
            if ((response[0] & 0x1F00) == 0x900)
                return true;
            if (waited >= 1.seconds)
                return false;
            if (waited >= 500.usecs)
                pause();
        }
    }

    bool transfer(uint sector, void[] data, bool writing)
    {
        while (data.length)
        {
            // Data to write may be a constant in flash, which not every host's DMA can read.
            immutable direct = !always_bounce && !writing && cast(size_t)data.ptr % sdmmc_buffer_alignment == 0;
            immutable size_t limit = (direct ? transfer_sectors : bounce_sectors) * sector_size;
            void[] part = data[0 .. data.length < limit ? data.length : limit];
            void[] buffer = direct ? part : bounce[0 .. part.length];
            if (writing)
                buffer[] = part[];
            immutable ubyte index = cast(ubyte)((writing ? 24 : 17) + (part.length > sector_size));
            for (uint tries = 3; !(accept(index, by_sector ? sector : sector * sector_size, SdmmcResponse.r1, buffer, writing) && (!writing || settle())); )
            {
                if (--tries == 0)
                    return false;
                run(12, 0, SdmmcResponse.r1b);
                if (!settle(false))
                    return false;
            }
            if (!writing && !direct)
                part[] = buffer[];
            sector += cast(uint)(part.length / sector_size);
            data = data[part.length .. $];
        }
        return true;
    }

private:
    shared uint _claim;
    shared uint _live;
}

__gshared CardSlot[num_sdmmc] _slots;
__gshared ubyte _changed;

void card_changed(SdmmcCardDetect)
{
    ring_from_isr(_changed);
}

immutable BlockOps card_ops = {
    attach: &card_attach,
    present: &card_present,
    read: &card_read,
    write: &card_write,
    sync: &card_sync,
};

bool card_present(void* context, uint generation)
    => (cast(CardSlot*)context).present(generation);

bool card_attach(void* context, ubyte partition, Pause pause, out BlockExtent extent)
{
    CardSlot* slot = cast(CardSlot*)context;
    if (!slot.enter(slot.current, pause))
        return false;
    extent = slot.extents[partition];
    slot.release();
    return extent.count != 0;
}

bool card_read(void* context, uint generation, Pause pause, uint sector, ubyte[] data)
    => access(context, generation, pause, sector, data, false);

bool card_write(void* context, uint generation, Pause pause, uint sector, const(ubyte)[] data)
    => access(context, generation, pause, sector, cast(void[])data, true);

bool card_sync(void* context, uint generation, Pause pause)
    => access(context, generation, pause, 0, null, false);

// A card that stops answering is withdrawn; its object identifies it again, or finds another. No data only syncs.
bool access(void* context, uint generation, Pause pause, uint sector, void[] data, bool writing)
{
    CardSlot* slot = cast(CardSlot*)context;
    if (!slot.enter(generation, pause))
        return false;
    immutable done = data.length ? slot.transfer(sector, data, writing) : slot.settle();
    if (!done && !slot.settle(false))
        slot.withdraw();
    slot.release();
    return done;
}

void identify_pause()
{
    fibre_sleep(1.msecs);
}

Identified identify(CardSlot* slot, SdmmcBusWidth width)
{
    slot.pause = &identify_pause;
    slot.rca = 0;
    slot.extents[] = BlockExtent();
    if (!configure(*slot, SdmmcBusWidth.one, 400_000))
        return Identified.failed;
    fibre_sleep(2.msecs);

    slot.run(0, 0, SdmmcResponse.none);
    fibre_sleep(1.msecs);
    // Only a version 2 card answers; it echoes the pattern if it accepts 3.3 V.
    immutable version2 = slot.run(8, 0x1AA, SdmmcResponse.r7);
    if (version2 && (slot.response[0] & 0xFFF) != 0x1AA)
        return Identified.unsupported;

    immutable deadline = getTime() + 1500.msecs;
    for (bool answered = version2; ; answered = true)
    {
        // The R1 to the first CMD55 can still carry the illegal-command flag a version 1 card raised for CMD8.
        if (!slot.run(55, 0, SdmmcResponse.r1))
            return answered || slot.error != SdmmcError.timeout ? Identified.failed : Identified.no_card;
        if (!slot.run(41, 0x00FF8000 | (version2 ? 1 << 30 : 0), SdmmcResponse.r3))
            return Identified.unsupported;
        if (slot.response[0] >> 31)
            break;
        if (getTime() >= deadline)
            return Identified.failed;
        fibre_sleep(10.msecs);
    }
    slot.by_sector = (slot.response[0] >> 30) & 1;

    if (!slot.run(2, 0, SdmmcResponse.r2) || !slot.run(3, 0, SdmmcResponse.r6))
        return Identified.failed;
    slot.rca = slot.response[0] & 0xFFFF0000;

    if (!slot.run(9, slot.rca, SdmmcResponse.r2))
        return Identified.failed;
    slot.capacity = csd_sectors(slot.response);
    if (!slot.capacity)
        return Identified.unsupported;
    slot.read_only = (slot.response[0] & 0x3000) != 0;

    if (!slot.accept(7, slot.rca, SdmmcResponse.r1b) ||
        (!slot.by_sector && !slot.accept(16, sector_size)) ||
        (width == SdmmcBusWidth.four && !(slot.accept(55, slot.rca) && slot.accept(6, 2))) ||
        !configure(*slot, width, 25_000_000))
        return Identified.failed;

    ubyte[sector_size] boot = void;
    if (!slot.transfer(0, boot[], false))
        return Identified.failed;
    Partition[4] partitions;
    if (!read_partitions(boot, slot.capacity, partitions))
        slot.extents[0].count = slot.capacity;
    foreach (i, ref partition; partitions)
    {
        slot.extents[i + 1].first = partition.first;
        slot.extents[i + 1].count = partition.count;
    }
    return Identified.ready;
}

bool configure(ref CardSlot slot, SdmmcBusWidth width, uint clock)
{
    version (unittest)
        if (_fake)
            return true;
    return sdmmc_set_bus_width(slot.host, width) && sdmmc_set_clock(slot.host, clock);
}

// 0 for a layout or capacity this driver cannot address.
uint csd_sectors(ref const uint[4] csd)
{
    uint field(uint low, uint bits)
    {
        immutable ulong pair = csd[low / 32] | (low / 32 < 3 ? ulong(csd[low / 32 + 1]) << 32 : 0);
        return cast(uint)(pair >> low % 32) & ((1 << bits) - 1);
    }
    ulong sectors;
    switch (field(126, 2))
    {
        case 0:
            immutable block_bits = field(80, 4);
            if (block_bits < 9 || block_bits > 11)
                return 0;
            sectors = ulong(field(62, 12) + 1) << (field(47, 3) + 2 + block_bits - 9);
            break;
        case 1:
            sectors = ulong(field(48, 22) + 1) * 1024;
            break;
        default:
            return 0;
    }
    return sectors > uint.max ? 0 : cast(uint)sectors;
}


version (unittest)
{
    struct FakeCard
    {
    nothrow @nogc:
        enum uint total = 4096;
        ubyte[] medium;
        uint selected, writes, fail_reads;
        ubyte ready_after = 2;
        bool removed, application, wide, by_byte;

        SdmmcError execute(ref const SdmmcCommand command, ref uint[4] response)
        {
            immutable app = application;
            application = false;
            response = 0;
            response[0] = 0x900;
            if (removed)
                return SdmmcError.timeout;
            switch (command.index)
            {
                case 16:
                    assert(command.argument == sector_size);
                    break;
                case 0, 2, 7, 12, 13:
                    break;
                case 3:
                    response[0] = 0x12340520;
                    break;
                case 6:
                    wide = app && command.argument == 2;
                    break;
                case 8:
                    response[0] = command.argument;
                    break;
                case 9:
                    response = [0, uint(total / 1024 - 1) << 16, 0, 1u << 30];
                    break;
                case 41:
                    assert(app);
                    response[0] = (by_byte ? 0x00FF8000 : 0x40FF8000) | (ready_after == 0 ? 1u << 31 : 0);
                    ready_after -= ready_after != 0;
                    break;
                case 55:
                    application = true;
                    break;
                case 17, 18:
                    if (fail_reads)
                    {
                        --fail_reads;
                        return SdmmcError.crc;
                    }
                    (cast(ubyte[])command.read_data)[] = medium[(by_byte ? command.argument : command.argument * sector_size) .. $][0 .. command.read_data.length];
                    break;
                case 24, 25:
                    ++writes;
                    medium[(by_byte ? command.argument : command.argument * sector_size) .. $][0 .. command.write_data.length] = cast(const(ubyte)[])command.write_data;
                    break;
                default:
                    assert(false);
            }
            return SdmmcError.none;
        }
    }
}

unittest
{
    uint[4] csd = [0, 7 << 15 | 3u << 30, 9 << 16 | 0, 0];
    assert(csd_sectors(csd) == 4 << 9);
    // Read from a 480 MB card.
    csd = [0x16800000, 0xEEBBFF9F, 0x535A90EF, 0x007F0032];
    assert(csd_sectors(csd) == 983_040);
    csd = [0, 0x3B37 << 16, 0, 1u << 30];
    assert(csd_sectors(csd) == (0x3B37 + 1) * 1024);
    csd[3] = 2u << 30;
    assert(csd_sectors(csd) == 0);

    import urt.async : async_update;

    static void no_pause() {}

    __gshared CardSlot slot;
    __gshared FakeCard card;
    card.medium = cast(ubyte[])alloc(FakeCard.total * sector_size);
    card.medium[] = 0;
    scope (exit) free(card.medium);
    slot.bounce = cast(ubyte[])alloc(bounce_sectors * sector_size);
    scope (exit) free(slot.bounce);
    _fake = &card;
    scope (exit) _fake = null;

    Identified probe()
    {
        auto promise = async(&identify, &slot, SdmmcBusWidth.four);
        while (!promise.finished)
            async_update();
        Identified result = promise.result;
        free_promise(promise);
        return result;
    }

    card.removed = true;
    assert(probe() == Identified.no_card);
    card.removed = false;
    assert(probe() == Identified.ready && card.wide && slot.by_sector && slot.rca == 0x12340000);
    assert(slot.capacity == FakeCard.total && slot.extents[0].count == FakeCard.total && !slot.extents[1].count);

    ubyte[] boot = card.medium[0 .. sector_size];
    boot[446 + 4] = 0x0C;
    boot[446 + 9] = 4;
    boot[446 + 13] = 8;
    boot[510] = 0x55;
    boot[511] = 0xAA;
    assert(probe() == Identified.ready && !slot.extents[0].count);
    slot.publish();

    BlockRegion region;
    assert(!region.attach(BlockSource(&slot, &card_ops, 2), &no_pause));
    assert(region.attach(BlockSource(&slot, &card_ops, 1), &no_pause) && region.sectors == 2048);
    enum uint last = 2048 - (bounce_sectors + 2);
    ubyte[(bounce_sectors + 2) * sector_size] data = 0x5A, copy;
    assert(region.write(last, data[]) && !region.write(last + 1, data[]) && region.sync());
    assert(card.medium[(1024 + last) * sector_size] == 0x5A && card.medium[(1024 + last) * sector_size - 1] == 0);
    card.fail_reads = 2;
    assert(region.read(last, copy[]) && copy == data && region.present);

    card.fail_reads = 3;
    assert(!region.read(0, copy[]) && region.present && region.read(0, copy[]));

    // A replacement card must never see I/O meant for the one before it.
    card.removed = true;
    assert(!region.read(0, copy[]) && !region.present);
    card.removed = false;
    assert(probe() == Identified.ready);
    slot.publish();
    immutable writes = card.writes;
    assert(!region.write(0, data[]) && card.writes == writes);
    assert(region.attach(BlockSource(&slot, &card_ops, 1), &no_pause) && region.write(0, data[]));

    // A standard capacity card takes byte addresses.
    card.by_byte = true;
    assert(probe() == Identified.ready && !slot.by_sector);
    slot.publish();
    data[] = 0xA5;
    assert(region.attach(BlockSource(&slot, &card_ops, 1), &no_pause) && region.write(100, data[]));
    assert(card.medium[1124 * sector_size] == 0xA5 && region.read(100, copy[]) && copy == data);
}
