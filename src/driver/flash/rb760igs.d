module driver.flash.rb760igs;

version (Rb760igs):

import urt.driver.flash : FlashPartition, FlashUse;
import urt.driver.spi;

import driver.flash : FlashRegion;
import driver.flash.nor : SpiNor, spi_nor_erase_size;

nothrow @nogc:

private enum uint routerboot_size = 0x4_0000;

bool board_flash_partition(size_t index, out FlashPartition partition)
{
    if (index >= partitions.length)
        return false;
    partition = partitions[index];
    return true;
}

FlashRegion board_flash_region(FlashUse use)
{
    foreach (ref const partition; partitions)
    {
        if (partition.use != use)
            continue;
        if (!_bus.is_open)
        {
            SpiBusConfig config;
            config.frequency = 33_000_000;
            config.cs_line = 0;
            if (!spi_open(_bus, 0, config).succeeded)
                return FlashRegion();
            _nor = SpiNor(&_bus, &transfer, 0, flash_size, true);
        }
        return _nor.region().slice(partition.address, partition.size);
    }
    return FlashRegion();
}

version (fs_yaffs)
FlashRegion board_volume(const(char)[])
    => board_flash_region(FlashUse.filesystem);

private:

enum uint flash_size = 0x100_0000;
immutable FlashPartition[2] partitions = [
    { address: 0, size: routerboot_size, erase_size: spi_nor_erase_size,
      label: "RouterBoot", program_size: 1, use: FlashUse.bootloader },
    { address: routerboot_size, size: flash_size - routerboot_size, erase_size: spi_nor_erase_size,
      label: "firmware", program_size: 1, use: FlashUse.filesystem },
];

__gshared SpiBus _bus;
__gshared SpiNor _nor;

bool transfer(void* context, const(ubyte)[] command, ubyte[] response)
{
    auto bus = cast(SpiBus*)context;
    SpiTransfer request;
    request.write_data = command;
    request.read_data = response;
    SpiOperation operation;
    return spi_submit(*bus, operation, request) && operation.state == SpiOperationState.complete;
}
