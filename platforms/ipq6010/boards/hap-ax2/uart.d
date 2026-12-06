module uart;

import urt.driver.arm64.timer : GenericTimer;
import urt.driver.irq : irq_global_disable, irq_global_enable, irq_handler_set, irq_init,
    irq_line_disable, irq_line_enable, irq_line_set_priority, timer_irq_line;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

extern(C) void probe_main()
{
    if (!uart_puts("\r\nOpenWatt hAP ax2: RouterBOOT entered freestanding D\r\n"))
        return;

    const timer = GenericTimer.from_cpu();
    if (timer.frequency < 1000)
    {
        uart_puts("ARM timer: invalid CNTFRQ\r\n");
        return;
    }

    char[10] digits = void;
    size_t offset = digits.length;
    uint frequency = timer.frequency;
    do
    {
        digits[--offset] = cast(char)('0' + frequency % 10);
        frequency /= 10;
    }
    while (frequency);

    uart_puts("ARM counter: ");
    uart_puts(digits[offset .. $]);
    uart_puts(" Hz\r\n");

    immutable start = timer.read();
    immutable deadline = start + timer.ticks_at(1_000_000);
    timer.arm(deadline);
    bool expired;
    foreach (i; 0 .. poll_limit)
    {
        if (timer.expired())
        {
            expired = timer.read() >= deadline;
            break;
        }
    }
    timer.disable();
    uart_puts(expired ? "ARM timer: 1 ms compare fired\r\n" : "ARM timer: compare failed\r\n");
    if (expired)
        uart_puts(test_timer_irq(timer) ? "GIC: timer IRQ delivered\r\n" : "GIC: timer IRQ missing\r\n");
}

private:

__gshared ubyte irq_seen;

bool test_timer_irq(GenericTimer timer)
{
    irq_init();
    immutable line = timer_irq_line(timer.at_el2);
    irq_handler_set(line, &on_timer_irq);
    irq_line_set_priority(line, 0xa0);
    irq_line_enable(line);

    immutable start = timer.read();
    timer.arm(start + timer.ticks_at(1_000_000));
    irq_global_enable();
    immutable timeout = start + timer.ticks_at(10_000_000);
    foreach (i; 0 .. poll_limit)
    {
        if (volatileLoad(&irq_seen) || timer.read() >= timeout)
            break;
    }
    irq_global_disable();
    timer.disable();
    irq_line_disable(line);
    irq_handler_set(line, null);
    return volatileLoad(&irq_seen) != 0;
}

void on_timer_irq(uint)
{
    GenericTimer.from_cpu().disable();
    volatileStore(&irq_seen, 1);
}

bool uart_puts(scope const(char)[] bytes)
{
    if (!wait_tx(true))
        return false;

    write(uart_command, clear_tx_ready);
    write(uart_tx_count, cast(uint)bytes.length);
    read(uart_tx_count);

    for (size_t offset = 0; offset < bytes.length;)
    {
        if (!wait_tx(false))
            return false;

        uint word;
        for (uint shift = 0; shift < 32 && offset < bytes.length; shift += 8)
            word |= cast(uint)bytes[offset++] << shift;
        write(uart_fifo, word);
    }
    return true;
}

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
