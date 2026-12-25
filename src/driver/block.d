module driver.block;

nothrow @nogc:


enum uint sector_size = 512;

// Gives up the caller's context for about a millisecond.
alias Pause = void function() nothrow @nogc;

struct BlockExtent
{
    uint first;
    uint count;
    uint generation;
    bool read_only;
}

// Sectors are absolute on the medium. A generation names one insertion of it: once that ends, every call fails.
struct BlockOps
{
    bool function(void* context, ubyte partition, Pause pause, out BlockExtent extent) nothrow @nogc attach;
    bool function(void* context, uint generation) nothrow @nogc present;
    bool function(void* context, uint generation, Pause pause, uint sector, ubyte[] data) nothrow @nogc read;
    bool function(void* context, uint generation, Pause pause, uint sector, const(ubyte)[] data) nothrow @nogc write;
    bool function(void* context, uint generation, Pause pause) nothrow @nogc sync;
}

// Names a region whether or not its medium is present. The context must outlive every user.
struct BlockSource
{
    void* context;
    const(BlockOps)* ops;
    ubyte partition;
}

struct BlockRegion
{
nothrow @nogc:
    bool attach(BlockSource source, Pause pause)
    {
        _context = source.context;
        _ops = source.ops;
        _pause = pause;
        if (_ops && _ops.attach(_context, source.partition, pause, _extent))
            return true;
        this = BlockRegion();
        return false;
    }

    bool present() const
        => _ops && _ops.present(cast(void*)_context, _extent.generation);

    uint sectors() const => _extent.count;
    bool read_only() const => _extent.read_only;

    bool read(uint sector, ubyte[] data)
        => spans(sector, data.length) && _ops.read(_context, _extent.generation, _pause, _extent.first + sector, data);

    bool write(uint sector, const(ubyte)[] data)
        => !_extent.read_only && spans(sector, data.length) &&
            _ops.write(_context, _extent.generation, _pause, _extent.first + sector, data);

    bool sync()
        => _ops && _ops.sync(_context, _extent.generation, _pause);

private:
    void* _context;
    const(BlockOps)* _ops;
    Pause _pause;
    BlockExtent _extent;

    bool spans(uint sector, size_t length) const
        => _ops && length && length % sector_size == 0 && sector < _extent.count &&
            length / sector_size <= _extent.count - sector;
}

struct Partition
{
    uint first;
    uint count;
}

// False when the medium has no partition table. Entries keep their numbers in the table; an unused, extended or
// unusable one has no sectors, and a table that contradicts itself or the medium has none at all.
bool read_partitions(ref const ubyte[sector_size] sector, uint total, out Partition[4] partitions)
{
    if (sector[510] != 0x55 || sector[511] != 0xAA || is_volume(sector))
        return false;

    bool used;
    foreach (i, ref partition; partitions)
    {
        const(ubyte)[] entry = sector[446 + i * 16 .. 462 + i * 16];
        immutable type = entry[4];
        if (type == 0)
            continue;
        used = true;
        immutable first = little_endian(entry[8 .. 12]), count = little_endian(entry[12 .. 16]);
        bool bad = (entry[0] & 0x7F) || type == 0xEE || !first || !count || first >= total || count > total - first;
        if (!bad && (type == 0x05 || type == 0x0F || type == 0x85))
            continue;
        foreach (ref other; partitions[0 .. i])
            bad |= other.count && first < other.first + other.count && other.first < first + count;
        if (bad)
        {
            partitions[] = Partition();
            return true;
        }
        partition = Partition(first, count);
    }
    return used;
}


private:

// A volume's first sector carries the same signature as a partition table.
bool is_volume(ref const ubyte[sector_size] sector)
{
    if (sector[0] != 0xEB && sector[0] != 0xE9)
        return false;
    const(char)[] name = cast(const(char)[])sector[3 .. 11];
    if (name == "EXFAT   " || name == "NTFS    ")
        return true;
    immutable cluster = sector[13], tables = sector[16];
    return sector[11] == 0 && sector[12] == 2 && cluster && (cluster & (cluster - 1)) == 0 &&
        (sector[14] || sector[15]) && (tables == 1 || tables == 2);
}

uint little_endian(const(ubyte)[] bytes)
    => bytes[0] | bytes[1] << 8 | bytes[2] << 16 | uint(bytes[3]) << 24;


unittest
{
    ubyte[sector_size] sector;
    Partition[4] parts, none;

    void entry(size_t index, ubyte type, uint first, uint count)
    {
        ubyte[] e = sector[446 + index * 16 .. 462 + index * 16];
        e[0] = 0;
        e[4] = type;
        foreach (i; 0 .. 4)
        {
            e[8 + i] = cast(ubyte)(first >> 8 * i);
            e[12 + i] = cast(ubyte)(count >> 8 * i);
        }
    }

    assert(!read_partitions(sector, 10_000, parts));
    sector[510] = 0x55;
    sector[511] = 0xAA;
    assert(!read_partitions(sector, 10_000, parts));

    entry(1, 0x0C, 2048, 4000);
    entry(3, 0x83, 6048, 3952);
    assert(read_partitions(sector, 10_000, parts));
    assert(!parts[0].count && parts[1] == Partition(2048, 4000) && !parts[2].count && parts[3] == Partition(6048, 3952));
    assert(read_partitions(sector, 9_999, parts) && parts == none);

    entry(3, 0x83, 6047, 100);
    assert(read_partitions(sector, 10_000, parts) && parts == none);
    entry(3, 0x0F, 6048, 100);
    assert(read_partitions(sector, 10_000, parts) && !parts[3].count);
    entry(1, 0, 0, 0);
    assert(read_partitions(sector, 10_000, parts) && parts == none);
    entry(3, 0xEE, 1, 9_999);
    assert(read_partitions(sector, 10_000, parts) && parts == none);

    sector[0] = 0xEB;
    sector[12] = 2;
    sector[13] = 8;
    sector[14] = 32;
    sector[16] = 2;
    assert(!read_partitions(sector, 10_000, parts));

    struct Medium
    {
        uint generation = 1;
        uint last = uint.max;
    }
    static bool attach(void* context, ubyte, Pause, out BlockExtent extent) nothrow @nogc
    {
        extent = BlockExtent(100, 10, (cast(Medium*)context).generation);
        return true;
    }
    static bool present(void* context, uint generation) nothrow @nogc
        => (cast(Medium*)context).generation == generation;
    static bool read(void* context, uint, Pause, uint sector, ubyte[]) nothrow @nogc
    {
        (cast(Medium*)context).last = sector;
        return true;
    }
    static immutable BlockOps ops = { attach: &attach, present: &present, read: &read };

    Medium medium;
    BlockRegion region;
    ubyte[2 * sector_size] data;
    assert(!region.present && !region.read(0, data[]));
    assert(region.attach(BlockSource(&medium, &ops), null) && region.present);
    assert(region.read(8, data[]) && medium.last == 108);
    assert(!region.read(9, data[]) && !region.read(uint.max, data[]) && !region.read(0, data[0 .. 100]));
    ++medium.generation;
    assert(!region.present);
}
