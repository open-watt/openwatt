module driver.flash;

import urt.driver.flash : FlashPartition, has_flash;

nothrow @nogc:


struct FlashOps
{
    bool function(void* context, uint offset, ubyte[] data) nothrow @nogc read;
    bool function(void* context, uint offset, const(ubyte)[] data) nothrow @nogc program;
    bool function(void* context, uint offset, uint length) nothrow @nogc erase;
    bool function(void* context) nothrow @nogc sync;
}

// The provider context represents the region and must outlive its users.
struct FlashRegion
{
nothrow @nogc:
    this(void* context, const(FlashOps)* ops, uint size, uint erase_size, uint program_size)
    {
        _context = context;
        _ops = ops;
        _size = size;
        _erase_size = erase_size;
        _program_size = program_size;
    }

    uint size() const => _size;
    uint erase_size() const => _erase_size;
    uint program_size() const => _program_size;

    bool read(uint offset, ubyte[] data)
        => spans(offset, data.length) && _ops.read(_context, offset, data);

    // The range must already be erased or support the requested bit transitions.
    bool program(uint offset, const(ubyte)[] data)
        => spans(offset, data.length) && _program_size && offset % _program_size == 0 &&
            data.length % _program_size == 0 && _ops.program(_context, offset, data);

    bool erase(uint offset, uint length)
        => spans(offset, length) && _erase_size && offset % _erase_size == 0 &&
            length % _erase_size == 0 && _ops.erase(_context, offset, length);

    bool sync()
        => _ops && _ops.sync(_context);

private:
    bool spans(uint offset, size_t length) const
        => _ops && offset <= _size && length <= _size - offset;

    void* _context;
    const(FlashOps)* _ops;
    uint _size;
    uint _erase_size;
    uint _program_size;
}

static if (has_flash)
{
    import urt.driver.flash : flash_read, flash_program, flash_erase;

    FlashRegion platform_flash_region(ref FlashPartition partition)
        => FlashRegion(&partition, &platform_ops, partition.size, partition.erase_size, partition.program_size);

private:
    immutable FlashOps platform_ops = { read: &platform_read, program: &platform_program, erase: &platform_erase, sync: &platform_sync };

    bool platform_read(void* context, uint offset, ubyte[] data)
        => flash_read(*cast(FlashPartition*)context, offset, data);

    bool platform_program(void* context, uint offset, const(ubyte)[] data)
        => flash_program(*cast(FlashPartition*)context, offset, data);

    bool platform_erase(void* context, uint offset, uint length)
        => flash_erase(*cast(FlashPartition*)context, offset, length);

    bool platform_sync(void*)
        => true;
}
