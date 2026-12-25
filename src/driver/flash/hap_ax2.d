// The hAP ax2's NAND, split into the volumes RouterOS made.
module driver.flash.hap_ax2;

version (HapAx2):
version (fs_yaffs):

import urt.driver.nand;
import urt.fibre : yield;
import urt.log : log_error, log_info, log_warning;
import urt.time : get_time, MonoTime, msecs;

import driver.flash : FlashOps, FlashRegion;
import driver.fs : in_flash_worker, park_flash_worker, resume_flash_worker;

nothrow @nogc:


FlashRegion board_volume(const(char)[] name)
{
    if (!_geometry.blocks)
    {
        if (!nand_open(_geometry))
        {
            log_error("nand", "NAND did not identify");
            return FlashRegion();
        }
        log_info("nand", _geometry.blocks, " blocks of ", _geometry.pages_per_block, " pages, ", _geometry.page_size, " bytes each");
    }
    immutable size = _geometry.blocks * _geometry.block_size;
    auto device = FlashRegion(null, &ops, size, _geometry.block_size, _geometry.page_size);
    if (name == "boot")
        return device.slice(0, boot_size);
    if (name == "main")
        return device.slice(boot_size, size - boot_size);
    return FlashRegion();
}


private:

enum uint boot_size = 8 * 1024 * 1024;

immutable FlashOps ops = { read: &read, program: &program, erase: &erase, sync: &sync, is_bad: &is_bad };

__gshared NandGeometry _geometry;
__gshared NandOperation _operation;
__gshared ubyte[512] _tail;
__gshared bool _watching;
__gshared uint _started, _watched;

bool read(void*, uint offset, ubyte[] data)
{
    immutable within = offset % _geometry.page_size;
    if (within + data.length <= _geometry.page_size && within >= _geometry.page_size - _geometry.tail_size)
    {
        if (!run!nand_read_tail(offset / _geometry.page_size, _tail[0 .. _geometry.tail_size]))
            return false;
        immutable at = within - (_geometry.page_size - _geometry.tail_size);
        data[] = _tail[at .. at + data.length];
        return true;
    }
    if ((offset | data.length) % _geometry.page_size)
        return false;
    for (size_t at = 0; at < data.length; at += _geometry.page_size)
    {
        immutable page = cast(uint)((offset + at) / _geometry.page_size);
        if (!run!nand_read_page(page, data[at .. at + _geometry.page_size]))
            return false;
    }
    return true;
}

bool program(void*, uint offset, const(ubyte)[] data)
{
    for (size_t at = 0; at < data.length; at += _geometry.page_size)
    {
        if (!run!nand_program_page(cast(uint)((offset + at) / _geometry.page_size), data[at .. at + _geometry.page_size]))
            return false;
    }
    return true;
}

bool erase(void*, uint offset, uint length)
{
    for (uint at = 0; at < length; at += _geometry.block_size)
    {
        if (!run!nand_erase_block((offset + at) / _geometry.block_size))
            return false;
    }
    return true;
}

bool sync(void*)
    => true;

// The marker is checked in the first two pages, where the factory may have put it. A block that cannot be read is bad too.
bool is_bad(void*, uint offset)
{
    immutable page = offset / _geometry.page_size;
    foreach (i; 0 .. 2)
    {
        if (!run!nand_read_marker(page + i) || _operation.marker != 0xFF)
        {
            log_info("nand", "block ", offset / _geometry.block_size, " is bad");
            return true;
        }
    }
    return false;
}

// The DMA targets the driver's own buffer, so an abandoned wait leaves nothing pointing at the caller.
bool run(alias submit, Args...)(Args args)
{
    immutable parks = in_flash_worker();
    if (_operation.is_pending)
    {
        log_warning("nand", __traits(identifier, submit), " ", args[0], " refused: another operation is running");
        return false;
    }
    _operation.callback = parks ? &completed : null;
    if (parks)
        park_flash_worker();
    if (!submit(_operation, args))
    {
        if (parks)
            resume_flash_worker();
        return false;
    }
    ++_started;
    if (parks)
    {
        watch();
        yield();
    }
    else
    {
        immutable deadline = get_time() + stall_time;
        while (_operation.is_pending && get_time() < deadline) {}
        nand_abort(_operation);
    }
    if (_operation.state == NandOperationState.error)
        log_warning("nand", __traits(identifier, submit), " ", args[0], " failed: ", _operation.error);
    return _operation.state == NandOperationState.complete;
}

bool completed(ref NandOperation, bool in_interrupt)
    => resume_flash_worker(in_interrupt);

// One timer covers a run of operations. It aborts an operation that is still pending a whole period after it was seen.
enum stall_time = 100.msecs;

void watch()
{
    import manager : g_app;
    if (_watching)
        return;
    _watching = true;
    _watched = _started;
    g_app.schedule(get_time() + stall_time, (MonoTime) {
        _watching = false;
        if (!_operation.is_pending)
            return;
        if (_watched == _started)
            nand_abort(_operation);
        else
            watch();
    });
}
