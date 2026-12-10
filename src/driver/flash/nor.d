// SPDX-License-Identifier: MIT
// Copyright (c) 2025 Manu Evans

module driver.flash.nor;

import driver.flash : FlashOps, FlashRegion;
import urt.fibre : aborting, is_in_fibre, fibre_sleep = sleep;
import urt.system : thread_sleep = sleep;
import urt.time : Duration, get_time, msecs, usecs;

nothrow @nogc:


enum uint spi_nor_erase_size = 4096;

// A transfer completes before returning and holds chip select across both buffers.
alias SpiNorTransfer = bool function(void* context, const(ubyte)[] command, ubyte[] response) nothrow @nogc;

struct SpiNor
{
nothrow @nogc:
    this(void* context, SpiNorTransfer transfer, uint base, uint size)
    {
        _context = context;
        _transfer = transfer;
        _base = base;
        _size = size;
    }

    FlashRegion region()
    {
        if (!_transfer || !_size || _base >= address_limit || _size > address_limit - _base ||
            (_base | _size) % spi_nor_erase_size)
            return FlashRegion();
        return FlashRegion(&this, &ops, _size, spi_nor_erase_size, 1);
    }

    bool busy() const => _busy;

private:
    void* _context;
    SpiNorTransfer _transfer;
    uint _base;
    uint _size;
    bool _busy;

    bool read(uint offset, ubyte[] data)
    {
        if (_busy)
            return false;
        if (!data.length)
            return true;
        _busy = true;
        scope (exit) _busy = false;
        immutable header = address_command(0x03, _base + offset);
        return _transfer(_context, header[], data);
    }

    bool erase(uint offset, uint length)
    {
        if (_busy)
            return false;
        _busy = true;
        scope (exit) _busy = false;
        for (uint address = _base + offset; length; address += spi_nor_erase_size, length -= spi_nor_erase_size)
        {
            immutable header = address_command(0x20, address);
            if (!write_enable() || !_transfer(_context, header[], null) || !wait_ready(500.msecs, 1.msecs))
                return false;
        }
        return true;
    }

    bool program(uint offset, const(ubyte)[] data)
    {
        if (_busy)
            return false;
        _busy = true;
        scope (exit) _busy = false;
        uint address = _base + offset;
        while (data.length)
        {
            immutable remaining = page_size - (address & (page_size - 1));
            immutable count = cast(uint)(data.length < remaining ? data.length : remaining);
            bool blank = true;
            foreach (b; data[0 .. count])
                blank &= b == 0xff;
            if (!blank)
            {
                ubyte[4 + page_size] frame = void;
                frame[0 .. 4] = address_command(0x02, address);
                frame[4 .. 4 + count] = data[0 .. count];
                if (!write_enable() || !_transfer(_context, frame[0 .. 4 + count], null) || !wait_ready(5.msecs, 200.usecs))
                    return false;
            }
            address += count;
            data = data[count .. $];
        }
        return true;
    }

    bool status(out ubyte value)
    {
        static immutable ubyte[1] command = [0x05];
        return _transfer(_context, command[], (&value)[0 .. 1]);
    }

    bool write_enable()
    {
        static immutable ubyte[1] command = [0x06];
        ubyte value;
        return _transfer(_context, command[], null) && status(value) && (value & write_enabled) != 0;
    }

    bool wait_ready(Duration limit, Duration interval)
    {
        immutable deadline = get_time() + limit;
        for (;;)
        {
            ubyte value;
            if (!status(value))
                return false;
            if (!(value & write_in_progress))
                return true;
            if (get_time() >= deadline || aborting())
                return false;
            if (is_in_fibre())
                fibre_sleep(interval);
            else
                thread_sleep(interval);
        }
    }
}


private:

enum uint address_limit = 1 << 24;
enum uint page_size = 256;
enum ubyte write_in_progress = 1;
enum ubyte write_enabled = 2;

ubyte[4] address_command(ubyte command, uint address)
    => [command, cast(ubyte)(address >> 16), cast(ubyte)(address >> 8), cast(ubyte)address];

immutable FlashOps ops = { read: &read, program: &program, erase: &erase, sync: &sync };

bool read(void* context, uint offset, ubyte[] data)
    => (cast(SpiNor*)context).read(offset, data);

bool program(void* context, uint offset, const(ubyte)[] data)
    => (cast(SpiNor*)context).program(offset, data);

bool erase(void* context, uint offset, uint length)
    => (cast(SpiNor*)context).erase(offset, length);

bool sync(void* context)
    => !(cast(SpiNor*)context).busy();


unittest
{
    struct Chip
    {
        ubyte[3 * spi_nor_erase_size] bytes;
        bool enabled;
        uint programs;
        uint erases;

        static bool transfer(void* context, const(ubyte)[] command, ubyte[] response) nothrow @nogc
        {
            auto chip = cast(Chip*)context;
            if (command[0] == 0x06)
            {
                chip.enabled = true;
                return true;
            }
            if (command[0] == 0x05)
            {
                response[0] = chip.enabled ? write_enabled : 0;
                return true;
            }
            uint address = (cast(uint)command[1] << 16) | (cast(uint)command[2] << 8) | command[3];
            switch (command[0])
            {
                case 0x03:
                    response[] = chip.bytes[address .. address + response.length];
                    return true;
                case 0x20:
                    assert(chip.enabled && address % spi_nor_erase_size == 0);
                    chip.bytes[address .. address + spi_nor_erase_size] = 0xff;
                    ++chip.erases;
                    break;
                case 0x02:
                    const data = command[4 .. $];
                    assert(chip.enabled && data.length <= page_size - address % page_size);
                    chip.bytes[address .. address + data.length] &= data[];
                    ++chip.programs;
                    break;
                default:
                    return false;
            }
            chip.enabled = false;
            return true;
        }
    }

    Chip chip;
    SpiNor nor = SpiNor(&chip, &Chip.transfer, spi_nor_erase_size, 2 * spi_nor_erase_size);
    FlashRegion region = nor.region();
    assert(region.erase_size == spi_nor_erase_size && region.program_size == 1);
    assert(!region.erase(1, spi_nor_erase_size));
    assert(!region.erase(spi_nor_erase_size, region.size));
    assert(region.erase(0, region.size) && chip.erases == 2);
    assert(chip.bytes[spi_nor_erase_size - 1] == 0 && chip.bytes[spi_nor_erase_size] == 0xff);

    ubyte[20] written, readback;
    written[] = 0x5a;
    assert(region.program(250, written[]) && chip.programs == 2);
    assert(region.read(250, readback[]) && readback[] == written[]);
    assert(!region.read(region.size - 1, readback[]));
    written[] = 0xff;
    assert(region.program(250, written[]) && chip.programs == 2 && region.sync());

    SpiNor outside_encoding = SpiNor(&chip, &Chip.transfer, address_limit, spi_nor_erase_size);
    assert(outside_encoding.region().size == 0);
}
