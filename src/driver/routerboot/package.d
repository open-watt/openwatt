// MikroTik RouterBOOT's factory data: the board's serial, MACs and model as tagged records in flash.
module driver.routerboot;

version (RouterBoot):

import urt.endian : littleEndianToNative, nativeToLittleEndian;
import urt.hash : fnv1a64;

version (MT7621)
    import urt.driver.mt7621.ethernet : set_base_address;
else version (Qualcomm)
    import urt.driver.qualcomm.ethernet : set_base_address = set_conduit_address;

nothrow @nogc:

void routerboot_init_ethernet()
{
    ubyte[6] address;
    if (board_base_mac(address))
        set_base_address(address);
}

ulong board_unique_id()
{
    auto serial = hard_config_tag(Tag.serial);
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

    ubyte[6] mac = void;
    if (!board_base_mac(mac))
        return 0;
    ulong id;
    foreach (b; mac)
        id = id << 8 | b;
    return id;
}

bool board_base_mac(ref ubyte[6] address)
{
    const mac = hard_config_tag(Tag.mac_address);
    if (mac.length < address.length || (mac[0] & 1) || mac[0 .. address.length] == ubyte[6].init[])
        return false;
    address[] = mac[0 .. address.length];
    return true;
}

version (MT7621)
{
    enum bool has_download_mode = true;

    // Arms RouterBOOT's "try Ethernet once, then NAND" for the next reset; RouterBOOT disarms it itself.
    bool system_reset_to_bootloader()
    {
        import urt.driver.reset : system_reset;

        if (!netboot_once())
            return false;
        system_reset();
    }
}
else
{
    enum bool has_download_mode = false;

    bool system_reset_to_bootloader() => false;
}

private:

enum Tag : ushort
{
    mac_address = 0x04,
    serial      = 0x0B,
}

enum uint hard_config_magic = 0x6472_6148;

const(ubyte)[] hard_config_tag(ushort tag) => find_tag(hard_config(), tag);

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
else
{
    alias Copy = ubyte[sector_size];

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
    import urt.driver.mt7621.spi_nor : nor_busy, nor_erase_sector, nor_program;

    enum uint nor_window = 0xBFC0_0000;
    enum uint soft_config_magic = 0x7466_6F53;
    enum ushort boot_device_tag = 0x03;
    enum uint boot_device_eth_once = 3;
    enum uint sector_size = 0x1000;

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
        if (!nor_erase_sector(flash) || !nor_program(flash, s[]))
            return false;
        foreach (i; 0 .. sector_size / 4)
            if (mmio_read(sector + i * 4) != littleEndianToNative!uint(s[i * 4 .. i * 4 + 4][0 .. 4]))
                return false;
        return true;
    }

    // RouterBOOT's own partition is the first 256K of the NOR; both configs sit on 4K sectors inside it.
    uint load(uint magic, ref Sector s)
    {
        if (nor_busy())
            return 0;
        for (uint sector = nor_window; sector < nor_window + 0x4_0000; sector += sector_size)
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
