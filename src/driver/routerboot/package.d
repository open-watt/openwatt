// MikroTik RouterBOOT's factory data: the board's serial, MACs and model as tagged records in flash.
module driver.routerboot;

import urt.endian : littleEndianToNative, nativeToLittleEndian;
import urt.hash : fnv1a64;

version (MT7621) version = RouterBootSpiNor;
else version (HapAc2) version = RouterBootSpiNor;

version (RouterBootSpiNor)
{
    import urt.driver.spi : SpiBus, SpiBusConfig, SpiOperation, SpiOperationState, SpiTransfer, spi_open, spi_submit;
    import driver.flash.nor : SpiNor, spi_nor_erase_size;
}

nothrow @nogc:

version (RouterBoot)
{
    void routerboot_init_ethernet()
    {
        version (MT7621)
            import urt.driver.mt7621.ethernet : set_base_address;
        else version (IPQ6010)
            import urt.driver.ipq6010.ethernet : set_base_address;
        else version (IPQ4018)
            import urt.driver.qualcomm.ethernet : set_base_address = set_conduit_address;

        ubyte[6] address;
        if (board_base_mac(address))
            set_base_address(address);
    }

    ulong board_unique_id()
    {
        ubyte[6] mac = void;
        return unique_id(hard_config_tag(Tag.serial), board_base_mac(mac) ? mac[] : null);
    }

    bool board_base_mac(ref ubyte[6] address) => base_mac(hard_config_tag(Tag.mac_address), address);
}

version (MT7621)
{
    enum bool has_netboot = true;

    // Arms RouterBOOT's "try Ethernet once, then NAND" for the next reset; RouterBOOT disarms it itself.
    bool system_reset_to_netboot()
    {
        import urt.driver.reset : ResetMark, reset_record_mark, system_reset;

        if (!netboot_once())
            return false;
        reset_record_mark(ResetMark.deliberate);
        system_reset();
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

version (RouterBoot)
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
else version (RouterBoot)
{
    version (MT7621)
        alias Copy = ubyte[sector_size];
    else version (HapAc2)
        alias Copy = ubyte[0x2000];

    align(4) __gshared Copy _copy;
    __gshared bool _loaded;

    const(ubyte)[] hard_config()
    {
        if (!_loaded)
            _loaded = load_hard_config(_copy);
        return _loaded ? _copy[4 .. $] : null;
    }
}

version (MT7621)
{
    import urt.driver.mt7621 : mmio_read;
    import urt.driver.spi : is_open;
    import driver.flash : FlashRegion;

    enum uint nor_window = 0xBFC0_0000;
    enum uint soft_config_magic = 0x7466_6F53;
    enum ushort boot_device_tag = 0x03;
    enum uint boot_device_eth_once = 3;
    enum uint sector_size = spi_nor_erase_size;
    enum uint routerboot_size = 0x4_0000;

    __gshared SpiBus _nor_bus;
    __gshared SpiNor _nor;

    FlashRegion routerboot_flash()
    {
        if (!_nor_bus.is_open)
        {
            SpiBusConfig config;
            config.frequency = 20_000_000;
            config.cs_line = 0;
            if (!spi_open(_nor_bus, 0, config))
                return FlashRegion();
            _nor = SpiNor(&_nor_bus, &nor_transfer, 0, routerboot_size);
        }
        return _nor.region();
    }

    alias Sector = ubyte[sector_size];

    bool load_hard_config(ref Sector s) => load(hard_config_magic, s) != 0;

    bool netboot_once()
    {
        align(4) Sector s = void;
        immutable sector = load(soft_config_magic, s);
        if (!sector)
            return false;
        immutable stored = littleEndianToNative!uint(s[4 .. 8]);
        if (soft_config_crc(s) != stored)
            return false;
        auto boot_device = find_soft_tag(s, boot_device_tag);
        if (boot_device.length != 4)
            return false;
        if (littleEndianToNative!uint(boot_device[0 .. 4]) == boot_device_eth_once)
            return true;
        boot_device[0 .. 4] = nativeToLittleEndian(boot_device_eth_once);
        s[4 .. 8] = nativeToLittleEndian(soft_config_crc(s));

        immutable flash = sector - nor_window;
        FlashRegion region = routerboot_flash();
        if (!region.erase(flash, sector_size) || !region.program(flash, s[]))
            return false;
        foreach (i; 0 .. sector_size / 4)
            if (mmio_read(sector + i * 4) != littleEndianToNative!uint(s[i * 4 .. i * 4 + 4][0 .. 4]))
                return false;
        return true;
    }

    // RouterBOOT's own partition is the first 256K of the NOR; both configs sit on 4K sectors inside it.
    uint load(uint magic, ref Sector s)
    {
        if (!_nor.sync())
            return 0;
        for (uint sector = nor_window; sector < nor_window + routerboot_size; sector += sector_size)
        {
            if (mmio_read(sector) != magic)
                continue;
            foreach (i; 0 .. sector_size / 4)
                s[i * 4 .. i * 4 + 4] = nativeToLittleEndian(mmio_read(sector + i * 4));
            return sector;
        }
        return 0;
    }

    // An Ethernet FCS over the whole sector with the CRC field as zero.
    uint soft_config_crc(ref Sector s)
    {
        import urt.crc : Algorithm, calculate_crc;

        s[4 .. 8] = 0;
        return calculate_crc!(Algorithm.crc32_iso_hdlc)(s[]);
    }

    ubyte[] find_soft_tag(ref Sector s, ushort tag) => cast(ubyte[])find_tag(s[8 .. $], tag);
}
else version (HapAc2)
{
    import urt.driver.spi : spi_close;

    // Only the known hard_config search range is needed. Its absolute position can vary.
    enum uint search_start = 0x8_0000, search_end = 0x10_0000;

    bool load_hard_config(ref Copy copy)
    {
        SpiBus bus;
        SpiBusConfig config;
        config.frequency = 12_000_000;
        config.cs_gpio = 54;
        if (!spi_open(bus, 0, config))
            return false;
        scope (exit) spi_close(bus);

        SpiNor nor = SpiNor(&bus, &nor_transfer, search_start, search_end - search_start);
        auto region = nor.region!false();
        for (uint offset = 0; offset + copy.length <= region.size; offset += spi_nor_erase_size)
        {
            if (!region.read(offset, copy[0 .. 4]))
                return false;
            if (littleEndianToNative!uint(copy[0 .. 4]) == hard_config_magic)
                return region.read(offset, copy[]);
        }
        return false;
    }
}

version (RouterBootSpiNor)
{
    bool nor_transfer(void* context, const(ubyte)[] command, ubyte[] response)
    {
        auto bus = cast(SpiBus*)context;
        SpiTransfer transfer;
        transfer.write_data = command;
        transfer.read_data = response;
        SpiOperation operation;
        return spi_submit(*bus, operation, transfer) && operation.state == SpiOperationState.complete;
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
