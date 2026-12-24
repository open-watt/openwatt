// MikroTik RouterBOOT's factory data: the board's serial, MACs and model as tagged records in flash.
module driver.boards.routerboot;

version (routerboot) version = RouterBootBuild;
else version (unittest) version = RouterBootBuild;
version (RouterBootBuild):

import urt.endian : littleEndianToNative, nativeToLittleEndian;
import driver.flash : FlashRegion, flash_sleep;
import urt.hash : fnv1a64;

version (MT7621) version = RouterBootSpiNor;
else version (HapAc2) version = RouterBootBusNor;
else version (HapAx2) version = RouterBootBusNor;
version (RouterBootBusNor) version = RouterBootSpiNor;

version (RouterBootBusNor)
{
    import urt.driver.spi : SpiBus, SpiBusConfig, SpiOperation, SpiOperationState, SpiTransfer, is_open, spi_open, spi_submit;
    import driver.flash.nor : SpiNor;
}

nothrow @nogc:

version (routerboot)
{
    // The board assigns factory addresses to physical ports, independently of interface names.
    bool board_port_mac(ubyte controller, ubyte port, ref ubyte[6] address)
    {
        version (MT7621)
            enum hex_s = true;
        else
            enum hex_s = false;
        return port_mac(hard_config_tag(Tag.mac_address), controller, port, hex_s, address);
    }

    ulong board_unique_id()
    {
        ubyte[6] mac = void;
        return unique_id(hard_config_tag(Tag.serial), board_base_mac(mac) ? mac[] : null);
    }

    bool board_base_mac(ref ubyte[6] address) => base_mac(hard_config_tag(Tag.mac_address), address);
}

enum BootDevice : uint
{
    ethernet = 0,
    flash_then_ethernet = 1,
    ethernet_once = 3,
    flash = 5,
}

version (RouterBootSpiNor)
{
    enum bool has_netboot = true;

    import manager.console.command : CommandState, CommandCompletionState;
    import urt.mem.alloc : alloc, free;
    import manager.plugin : DeclareStaticModule;
    import manager.console.session : Session;
    import urt.meta.nullable : Nullable;

    bool boot_settings_busy()
        => updating;

    // RouterBOOT clears its one-shot Ethernet selection after using it.
    CommandState netboot_command(Session session)
    {
        return start_boot_command(session, Nullable!BootDevice(BootDevice.ethernet_once), true);
    }

    private CommandState start_boot_command(Session session, Nullable!BootDevice mode, bool netboot = false)
    {
        if (updating)
        {
            session.write_line("RouterBOOT settings operation in progress");
            return null;
        }
        version (fs_yaffs)
        {
            import driver.fs : yaffs_request_active;
            import driver.ota_routerboot : ota_flash_busy;
            if (yaffs_request_active() || ota_flash_busy())
            {
                session.write_line("RouterBOOT flash operation in progress");
                return null;
            }
        }
        auto command = alloc!BootSettingsCommand(session, mode, netboot);
        if (command && command.start())
            return command;
        if (command)
            free(command);
        session.write_line("could not start RouterBOOT settings operation");
        return null;
    }

    private final class BootSettingsCommand : CommandState
    {
    nothrow @nogc:
        Nullable!BootDevice _mode;
        BootDevice _current;
        bool _netboot;
        bool _cancelled;
        bool _success;
        PreemptibleWorker _worker;

        this(Session session, Nullable!BootDevice mode, bool netboot)
        {
            super(session);
            _mode = mode;
            _netboot = netboot;
        }

        ~this() {}

        bool start()
        {
            if (!init_boot_worker(_worker))
                return false;
            updating = true;
            if (_worker.start(&access, cast(void*)this, null, null))
                return true;
            updating = false;
            return false;
        }

        static void access(void* context)
        {
            auto command = cast(BootSettingsCommand)context;
            BootDevice mode;
            if (command._mode)
                mode = command._mode.value;
            command._success = access_boot_device(command._current, command._mode ? &mode : null, command._netboot);
        }

        override CommandCompletionState update()
        {
            if (_worker.pending())
                _worker.resume();
            if (_worker.pending())
                return _cancelled ? CommandCompletionState.cancel_pending : CommandCompletionState.in_progress;
            updating = false;
            version (fs_yaffs)
            {
                import driver.fs : resume_yaffs_requests;
                resume_yaffs_requests();
            }
            if (_netboot && _success)
            {
                import driver.system : system_reboot;
                system_reboot();
            }
            if (_cancelled)
                return CommandCompletionState.cancelled;
            if (!_success)
                session.write_line(_netboot ? "reboot: could not arm a netboot" :
                                             "RouterBOOT settings unavailable or update failed");
            else
                print_boot_device(session, _current);
            return CommandCompletionState.finished;
        }

        override void request_cancel()
        {
            // Finish a flash transaction, including any rollback, before releasing the command.
            _cancelled = true;
        }
    }

    struct RouterBootModule
    {
        mixin DeclareStaticModule!"board.routerboot";
        static __gshared RouterBootModule module_state;

        void init() nothrow @nogc
        {
            import manager : g_app;
            g_app.console.register_command!(boot_mode, "boot-mode")("/system", &this);
        }

        CommandState boot_mode(Session session, Nullable!(const(char)[]) mode) nothrow @nogc
        {
            if (!mode)
                return start_boot_command(session, Nullable!BootDevice.init);
            BootDevice requested;
            switch (mode.value)
            {
            case "ethernet": requested = BootDevice.ethernet; break;
            case "flash-then-ethernet": requested = BootDevice.flash_then_ethernet; break;
            case "ethernet-once": requested = BootDevice.ethernet_once; break;
            case "flash": requested = BootDevice.flash; break;
            default:
                session.write_line("expected ethernet, flash-then-ethernet, ethernet-once or flash");
                return null;
            }
            return start_boot_command(session, Nullable!BootDevice(requested));
        }
    }

    private void print_boot_device(Session session, BootDevice current)
    {
        switch (current)
        {
        case BootDevice.ethernet: session.write_line("ethernet"); break;
        case BootDevice.flash_then_ethernet: session.write_line("flash-then-ethernet"); break;
        case BootDevice.ethernet_once: session.write_line("ethernet-once"); break;
        case BootDevice.flash: session.write_line("flash"); break;
        default: session.write_line("unknown boot device ", cast(uint)current); break;
        }
    }
}

private:

ulong unique_id(const(ubyte)[] serial, const(ubyte)[] mac)
{
    foreach (i, c; serial)
    {
        if (c == 0)
        {
            serial = serial[0 .. i];
            break;
        }
    }

    if (serial.length && serial.length <= 16)
    {
        ulong id;
        foreach (c; serial)
        {
            immutable v = c >= '0' && c <= '9' ? c - '0' : c >= 'A' && c <= 'F' ? c - 'A' + 10 : c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;
            if (v < 0)
            {
                id = 0;
                break;
            }
            id = id << 4 | v;
        }
        if (id)
            return id;
    }

    if (serial.length && serial.length <= 32)
    {
        bool printable = true;
        foreach (c; serial)
            printable &= c >= '0' && c <= '9' || c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c == '-';
        if (printable)
        {
            immutable id = fnv1a64(serial);
            return id ? id : 1;
        }
    }

    ulong id;
    foreach (b; mac)
        id = id << 8 | b;
    return id;
}

bool base_mac(const(ubyte)[] mac, ref ubyte[6] address)
{
    if (mac.length < address.length || (mac[0] & 1) || mac[0 .. address.length] == ubyte[6].init[])
        return false;
    address[] = mac[0 .. address.length];
    return true;
}

bool port_mac(const(ubyte)[] base, ubyte controller, ubyte port, bool hex_s, ref ubyte[6] address)
{
    // The hEX S exposes five GE1 copper ports and one GE2 SFP port.
    // Each hAP exposes one CPU-facing port for the entire switch.
    immutable copper_ports = hex_s ? 5u : 1u;
    uint offset;
    if (controller == 0 && port < copper_ports)
        offset = port;
    else if (hex_s && controller == 1 && port == 0)
        offset = copper_ports;
    else
        return false;
    if (!base_mac(base, address))
        return false;
    const suffix = ((address[3] << 16) | (address[4] << 8) | address[5]) + offset;
    if (suffix > 0xff_ffff)
        return false;
    address[3] = cast(ubyte)(suffix >> 16);
    address[4] = cast(ubyte)(suffix >> 8);
    address[5] = cast(ubyte)suffix;
    return true;
}

enum Tag : ushort
{
    mac_address = 0x04,
    serial      = 0x0B,
}

enum uint hard_config_magic = 0x6472_6148;

const(ubyte)[] find_tag(const(ubyte)[] records, ushort tag)
{
    while (records.length >= 4)
    {
        immutable node = littleEndianToNative!uint(records[0 .. 4]);
        immutable length = node >> 16;
        records = records[4 .. $];
        if (node == 0 || node == uint.max || length > records.length)
            break;
        if ((node & 0xffff) == tag)
            return records[0 .. length];
        immutable padded = (length + 3) & ~3u;
        records = padded < records.length ? records[padded .. $] : null;
    }
    return null;
}

version (routerboot)
    const(ubyte)[] hard_config_tag(ushort tag) => find_tag(hard_config(), tag);

version (IPQ6010)
{
    struct Snapshot
    {
        size_t address;
        size_t size;
    }

    extern(C) extern __gshared const Snapshot routerboot_hard_config;

    const(ubyte)[] hard_config()
    {
        auto data = (cast(const(ubyte)*)routerboot_hard_config.address)[0 .. routerboot_hard_config.size];
        if (data.length < 4 || littleEndianToNative!uint(data[0 .. 4]) != hard_config_magic)
            return null;
        return data[4 .. $];
    }
}
else version (routerboot)
{
    version (MT7621)
        alias Copy = ubyte[sector_size];
    else version (HapAc2)
        alias Copy = ubyte[0x2000];

    align(4) __gshared Copy _copy;
    __gshared bool _loaded;

    bool load_hard_config(ref Copy copy)
    {
        auto region = routerboot_flash();
        if (!region.sync())
            return false;
        for (uint offset; offset + copy.length <= region.size; offset += sector_size)
        {
            if (!region.read(offset, copy[0 .. 4]))
                return false;
            if (littleEndianToNative!uint(copy[0 .. 4]) == hard_config_magic)
                return region.read(offset, copy[]);
        }
        return false;
    }

    const(ubyte)[] hard_config()
    {
        if (!_loaded)
            _loaded = load_hard_config(_copy);
        return _loaded ? _copy[4 .. $] : null;
    }
}

version (MT7621)
{
    import urt.driver.flash : FlashUse;
    import driver.flash.rb760igs : board_flash_region;

    FlashRegion routerboot_flash() => board_flash_region(FlashUse.bootloader);
}
else version (RouterBootBusNor)
{
    // Only RouterBOOT's own configuration range is needed. The position of a sector within it can vary.
    version (HapAx2)
        enum uint search_start = 0x2c_0000, search_end = 0x34_0000, nor_size = search_end;
    else
        enum uint search_start = 0x8_0000, search_end = 0x10_0000, nor_size = 0x100_0000;

    __gshared SpiBus _nor_bus;
    __gshared SpiNor _nor;

    bool open_nor()
    {
        if (_nor_bus.is_open)
            return true;
        SpiBusConfig config;
        config.frequency = 24_000_000;
        version (HapAx2)
            config.cs_line = 0;
        else
            config.cs_gpio = 54;
        if (!spi_open(_nor_bus, 0, config))
            return false;
        _nor = SpiNor(&_nor_bus, &nor_transfer, 0, nor_size, supports_erase(16, 0xd8));
        return true;
    }

    FlashRegion routerboot_flash()
        => open_nor() ? _nor.region().slice(search_start, search_end - search_start) : FlashRegion();

    version (HapAc2) version (fs_yaffs)
    package(driver) FlashRegion board_volume(const(char)[])
    {
        ubyte[4] density;
        if (!open_nor() || !read_bfpt(4, density[]) || littleEndianToNative!uint(density) != nor_size * 8 - 1 || !supports_erase(12, 0x20))
            return FlashRegion();
        return _nor.region().slice(search_end, nor_size - search_end);
    }

    bool sfdp_read(uint address, ubyte[] data)
    {
        const ubyte[5] cmd = [0x5a, cast(ubyte)(address >> 16), cast(ubyte)(address >> 8), cast(ubyte)address, 0];
        return nor_transfer(&_nor_bus, cmd[], data);
    }

    bool read_bfpt(uint offset, ubyte[] data)
    {
        ubyte[8] header;
        if (!sfdp_read(0, header[]) || header[0 .. 4] != cast(const(ubyte)[])"SFDP" || header[5] != 1)
            return false;
        const count = header[6] + 1;
        foreach (i; 0 .. count)
        {
            if (!sfdp_read(8 + 8 * i, header[]))
                return false;
            if (header[0] != 0 || header[7] != 0xff || header[2] != 1 || header[3] * 4 < offset + data.length)
                continue;
            const base = header[4] | header[5] << 8 | header[6] << 16;
            return sfdp_read(base + offset, data);
        }
        return false;
    }

    bool supports_erase(uint size_log2, ubyte command)
    {
        ubyte[44] table;
        // BFPT DWORD 11 gives the page size, DWORDs 8 and 9 the erase types.
        if (!read_bfpt(0, table[]) || (table[40] >> 4) != 8 || (table[0] & 3) != 1 || table[1] != 0x20)
            return false;
        foreach (j; 0 .. 4)
            if (table[28 + 2*j] == size_log2 && table[29 + 2*j] == command)
                return true;
        return false;
    }
}

enum uint sector_size = 4096;
alias Sector = ubyte[sector_size];
enum uint soft_config_magic = 0x7466_6F53;

version (RouterBootSpiNor)
{
    __gshared bool updating;

    package(driver) bool access_boot_device(out BootDevice current, const(BootDevice)* requested, bool for_reboot = false)
        => access_region(routerboot_flash(), current, requested, for_reboot);
}

version (RouterBootSpiNor) version = TestableBootRegion;
else version (unittest) version = TestableBootRegion;

version (RouterBootSpiNor) version = RouterBootFibreWorker;
else version (unittest)
{
    version (FreeRTOS) {}
    else version = RouterBootFibreWorker;
}

version (RouterBootFibreWorker)
{
    import urt.async : PreemptibleWorker, PreemptibleWorkerPort;
    import urt.fibre : Fibre, default_stack_size;
    import urt.time : Duration;

    bool init_boot_worker(ref PreemptibleWorker worker, size_t stack_size = default_stack_size)
    {
        // NOR waits yield voluntarily. The console advances the worker when its wait expires.
        static void enter(void*, ref PreemptibleWorker, ref Fibre fibre, Duration, uint) nothrow @nogc
        {
            fibre.resume();
        }
        static void disarm(void*) nothrow @nogc {}
        return worker.init(PreemptibleWorkerPort(&enter, &disarm), stack_size);
    }

    unittest
    {
        // Neither worker admission nor an impossible stack may start the transaction.
        static void run(void* context) nothrow @nogc { *cast(bool*)context = true; }
        PreemptibleWorker worker;
        bool started;
        assert(!worker.start(&run, &started, null, null));
        static if (size_t.sizeof > uint.sizeof)
        {
            assert(init_boot_worker(worker, size_t.max));
            assert(!worker.start(&run, &started, null, null));
        }
        assert(!worker.pending() && !started);
    }
}

version (TestableBootRegion)
{
    bool access_region(FlashRegion region, out BootDevice current, const(BootDevice)* requested, bool for_reboot)
    {
        import urt.mem.alloc : alloc, free;
        if (region.size < sector_size || region.size % sector_size)
            return false;
        uint offset = uint.max;
        ubyte[4] header;
        for (uint pos = 0; pos <= region.size - sector_size; pos += sector_size)
        {
            if (!region.read(pos, header[]))
                return false;
            if (littleEndianToNative!uint(header) == soft_config_magic)
            {
                if (offset != uint.max)
                    return false;
                offset = pos;
            }
        }
        if (offset == uint.max)
            return false;
        auto scratch = alloc(sector_size);
        if (!scratch.ptr)
            return false;
        scope (exit) free(scratch);
        auto s = cast(Sector*)scratch.ptr;
        if (!region.read(offset, (*s)[]) || littleEndianToNative!uint((*s)[0 .. 4]) != soft_config_magic)
            return false;
        import urt.crc : Algorithm, calculate_crc;
        alias crc = calculate_crc!(Algorithm.crc32_iso_hdlc);
        immutable stored = littleEndianToNative!uint((*s)[4 .. 8]);
        (*s)[4 .. 8] = 0;
        if (crc((*s)[]) != stored)
            return false;
        auto tag = cast(ubyte[])find_tag((*s)[8 .. $], 3);
        if (tag.length != 4)
            return false;
        current = cast(BootDevice)littleEndianToNative!uint(tag[0 .. 4]);
        if (!requested || *requested == current || (for_reboot && current == BootDevice.ethernet))
            return true;
        version (RouterBootBusNor)
            if (!supports_erase(12, 0x20))
                return false;
        tag[0 .. 4] = nativeToLittleEndian(cast(uint)*requested);
        (*s)[4 .. 8] = nativeToLittleEndian(crc((*s)[]));
        if (!write_sector(region, offset, *s))
        {
            tag[0 .. 4] = nativeToLittleEndian(cast(uint)current);
            (*s)[4 .. 8] = nativeToLittleEndian(stored);
            if (!await_ready(region) || (!sector_matches(region, offset, *s) && !write_sector(region, offset, *s)))
            {
                import urt.log : log_error;
                log_error("routerboot", "settings recovery failed");
            }
            return false;
        }
        current = *requested;
        return true;
    }
}

// A failed transfer can leave an accepted erase/program running in the chip.
version (TestableBootRegion) bool await_ready(ref FlashRegion region)
{
    import urt.time : get_time, msecs;

    immutable deadline = get_time() + 1000.msecs;
    while (!region.sync())
    {
        if (get_time() >= deadline)
            return false;
        flash_sleep(1.msecs);
    }
    return true;
}

version (TestableBootRegion) bool write_sector(ref FlashRegion region, uint offset, ref Sector sector)
{
    if (region.erase_size != sector_size || !region.erase(offset, sector_size) ||
        !region.program(offset, sector[]) || !region.sync())
        return false;
    return sector_matches(region, offset, sector);
}

version (TestableBootRegion) bool sector_matches(ref FlashRegion region, uint offset, ref Sector sector)
{
    ubyte[128] verify = void;
    foreach (uint i; 0 .. sector_size / verify.sizeof)
    {
        const pos = i * cast(uint)verify.sizeof;
        if (!region.read(offset + pos, verify[]) || verify[] != sector[pos .. pos + verify.length])
            return false;
    }
    return true;
}

version (RouterBootBusNor)
{
    bool nor_transfer(void* context, const(ubyte)[] command, ubyte[] response)
    {
        import urt.fibre : is_in_fibre;
        import urt.time : get_time, usecs;

        auto bus = cast(SpiBus*)context;
        SpiTransfer transfer;
        transfer.write_data = command;
        transfer.read_data = response;
        SpiOperation operation;
        if (!spi_submit(*bus, operation, transfer))
            return false;
        // The controller holds this frame's buffers and cannot cancel, so there is no timeout. Short commands end within the spin.
        immutable spin_until = get_time() + 250.usecs;
        while (operation.is_pending)
        {
            if (is_in_fibre() && get_time() >= spin_until)
                flash_sleep(200.usecs);
        }
        return operation.state == SpiOperationState.complete;
    }
}

unittest
{
    static immutable ubyte[] records = [
        0x04, 0x00, 0x06, 0x00, 0x48, 0xa9, 0x8a, 0x6e, 0x3d, 0x8d, 0xff, 0xff,
        0x0b, 0x00, 0x0c, 0x00, 'H', 'C', 'Q', '0', '8', 'A', 'B', 'C', 'D', 'E', 0, 0,
        0x00, 0x00, 0x00, 0x00];
    assert(find_tag(records, Tag.mac_address) == records[4 .. 10]);
    assert(find_tag(records, Tag.serial) == records[16 .. 28]);
    assert(find_tag(records, 0x05) is null);
    assert(find_tag(records[0 .. 8], Tag.mac_address) is null);
    assert(find_tag(records[12 .. 20], Tag.serial) is null);
    static immutable ubyte[] erased = [0xff, 0xff, 0xff, 0xff, 0x04, 0x00, 0x06, 0x00];
    assert(find_tag(erased, Tag.mac_address) is null);

    ubyte[6] mac;
    assert(base_mac(records[4 .. 10], mac) && mac[] == records[4 .. 10]);
    assert(!base_mac(records[4 .. 9], mac));
    static immutable ubyte[6] multicast = [0x01, 0, 0, 0, 0, 1], zero = 0;
    assert(!base_mac(multicast[], mac));
    assert(!base_mac(zero[], mac));

    assert(unique_id(cast(const(ubyte)[])"8C1A2B3D", null) == 0x8C1A2B3D);
    assert(unique_id(cast(const(ubyte)[])"8c1a2b3d\0\0", null) == 0x8C1A2B3D);
    assert(unique_id(records[16 .. 28], null) == fnv1a64(cast(const(ubyte)[])"HCQ08ABCDE"));
    assert(unique_id(cast(const(ubyte)[])"0000", mac[]) == fnv1a64(cast(const(ubyte)[])"0000"));
    assert(unique_id(cast(const(ubyte)[])"HC Q", records[4 .. 10]) == 0x48a98a6e3d8d);
    assert(unique_id(null, null) == 0);
}

unittest
{
    import driver.flash : FlashOps;
    import urt.crc : Algorithm, calculate_crc;
    static struct Fake
    {
        Sector data;
        int writes;
        bool fail_program;
        bool fail_verify;
        uint busy_checks;
        bool delayed_program;
        static bool read(void* ctx, uint off, ubyte[] dst) nothrow @nogc
        {
            auto f = cast(Fake*)ctx;
            if (f.busy_checks) return false;
            dst[] = f.data[off .. off + dst.length];
            if (f.fail_verify && f.writes == 1)
                dst[0] ^= 1;
            return true;
        }
        static bool erase(void* ctx, uint, uint) nothrow @nogc
        {
            auto f = cast(Fake*)ctx;
            if (f.busy_checks) return false;
            f.data[] = 0xff;
            return true;
        }
        static bool program(void* ctx, uint, const(ubyte)[] data) nothrow @nogc
        {
            auto f = cast(Fake*)ctx;
            ++f.writes;
            if (f.fail_program && f.writes == 1)
            {
                f.data[0 .. 16] = data[0 .. 16];
                if (f.delayed_program) f.busy_checks = 3;
                return false;
            }
            f.data[] = data[];
            return true;
        }
        static bool sync(void* ctx) nothrow @nogc
        {
            auto f = cast(Fake*)ctx;
            if (!f.busy_checks) return true;
            --f.busy_checks;
            return false;
        }
    }
    static immutable FlashOps ops = {read: &Fake.read, program: &Fake.program, erase: &Fake.erase, sync: &Fake.sync};
    Sector original;
    original[0 .. 4] = nativeToLittleEndian(soft_config_magic);
    original[8 .. 12] = nativeToLittleEndian(0x0004_0003u);
    original[12 .. 16] = nativeToLittleEndian(1u);
    original[24 .. $] = 0x55;
    original[4 .. 8] = nativeToLittleEndian(calculate_crc!(Algorithm.crc32_iso_hdlc)(original[]));
    foreach (failure; 0 .. 4)
    {
        Fake flash;
        flash.data = original;
        flash.fail_program = failure == 1 || failure == 3;
        flash.delayed_program = failure == 3;
        flash.fail_verify = failure == 2;
        auto region = FlashRegion(&flash, &ops, sector_size, sector_size, 1);
        BootDevice current;
        immutable mode = BootDevice.ethernet;
        assert(access_region(region, current, null, false));
        assert(current == BootDevice.flash_then_ethernet && flash.writes == 0);
        if (flash.delayed_program)
        {
            import urt.async : async, async_update, free_promise;
            import urt.system : sleep;
            import urt.time : msecs;
            static bool update_mode(FlashRegion region, BootDevice* current, const(BootDevice)* mode) nothrow @nogc
            {
                return access_region(region, *current, mode, false);
            }
            auto work = async(&update_mode, region, &current, &mode);
            assert(!work.finished(), "rollback must yield while the NOR is busy");
            assert(flash.writes == 1 && flash.busy_checks > 0);
            while (!work.finished())
            {
                sleep(1.msecs);
                async_update();
            }
            assert(!work.result());
            free_promise(work);
        }
        else
            assert(access_region(region, current, &mode, false) == (failure == 0));
        if (failure)
            assert(flash.writes == 2 && flash.data == original);
        else
        {
            immutable once = BootDevice.ethernet_once;
            assert(access_region(region, current, &once, true));
            assert(current == BootDevice.ethernet && flash.writes == 1);
        }
    }
}

unittest
{
    static immutable ubyte[6] base = [0xc4, 0xad, 0x34, 0x00, 0xff, 0xfe];
    ubyte[6] address;
    foreach (ubyte port; 0 .. 5)
    {
        assert(port_mac(base[], 0, port, true, address));
        assert(address[0 .. 3] == base[0 .. 3]);
        assert((address[3] << 16 | address[4] << 8 | address[5]) == 0xfffe + port);
    }
    assert(port_mac(base[], 1, 0, true, address) && address == [0xc4, 0xad, 0x34, 1, 0, 3]);
    assert(port_mac(base[], 0, 0, false, address) && address == base);
    assert(!port_mac(base[], 0, 1, false, address));
    assert(!port_mac(base[], 1, 0, false, address));
    assert(!port_mac(base[], 0, 5, true, address));
    assert(!port_mac(null, 0, 0, true, address));
    static immutable ubyte[6] last = [2, 1, 2, 0xff, 0xff, 0xff];
    assert(!port_mac(last[], 0, 1, true, address));
}
