module uart;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

extern(C) void probe_main()
{
    enum banner = "\r\nOpenWatt hAP ax2: RouterBOOT entered freestanding D\r\n";

    if (!wait_tx(true))
        return;

    write(uart_command, clear_tx_ready);
    write(uart_tx_count, banner.length);
    read(uart_tx_count);

    foreach (offset; 0 .. (banner.length + 3) / 4)
    {
        if (!wait_tx(false))
            return;

        uint word;
        foreach (byte_index; 0 .. 4)
        {
            size_t index = offset * 4 + byte_index;
            if (index < banner.length)
                word |= cast(uint)banner[index] << (byte_index * 8);
        }
        write(uart_fifo, word);
    }
}

private:

// RouterBOOT already configures UARTDM on the related IPQ6010 Chateau.
enum size_t uart_base = 0x078b_1000;
enum uint uart_status = 0x08;
enum uint uart_command = 0x10;
enum uint uart_irq_status = 0x14;
enum uint uart_tx_count = 0x40;
enum uint uart_fifo = 0x70;
enum uint tx_empty = 1 << 3;
enum uint tx_fifo_ready = 1 << 2;
enum uint tx_irq_ready = 1 << 7;
enum uint clear_tx_ready = 0x300;
enum uint poll_limit = 0x20000;

uint read(uint offset) => volatileLoad(cast(uint*)(uart_base + offset));

void write(uint offset, uint value)
{
    volatileStore(cast(uint*)(uart_base + offset), value);
}

bool wait_tx(bool before_count)
{
    uint mask = before_count ? tx_empty : tx_fifo_ready;
    foreach (i; 0 .. poll_limit)
    {
        if (read(uart_status) & mask)
            return true;
        if (before_count && (read(uart_irq_status) & tx_irq_ready))
            return true;
    }
    return false;
}
