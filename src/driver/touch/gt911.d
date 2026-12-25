module driver.touch.gt911;

version (touch_gt911):

import urt.driver.i2c;
import urt.log : Log;
import urt.time : MonoTime, getTime, msecs;

import manager : g_app, ring, ring_from_isr;

import driver.touch;

nothrow @nogc:

struct GT911
{
nothrow @nogc:
    enum max_contacts = 5;
    bool identified;

    bool open(ubyte port, ref const I2cBusConfig config, ushort address, ubyte doorbell, TouchReport receive,
              MonoTime delegate() nothrow @nogc next_sample)
    {
        if (!i2c_open(bus, port, config))
            return false;
        this.address = address;
        this.doorbell = doorbell;
        this.receive = receive;
        this.next_sample = next_sample;
        operation.user_data = &this;
        operation.callback = &completed;
        identified = false;
        phase = Phase.identify;
        submit();
        return true;
    }

    // The bus owns the transfer's buffers until its completion.
    bool close()
    {
        g_app.cancel(&sample);
        if (operation.is_pending)
            return false;
        if (bus.is_open)
            i2c_close(bus);
        identified = false;
        return true;
    }

    void service()
    {
        if (!bus.is_open || !operation.is_done)
            return;
        if (operation.error != I2cError.none)
        {
            retry();
            return;
        }
        final switch (phase)
        {
            case Phase.identify:
                if (report[0 .. 3] != cast(const(ubyte)[])"911")
                {
                    retry();
                    return;
                }
                identified = true;
                failed = false;
                receive(null);
                log.info("GT911 online");
                phase = Phase.read;
                break;
            case Phase.read:
                failed = false;
                if (report[0] & 0x80)
                {
                    phase = Phase.ack;
                    submit();
                    return;
                }
                break;
            case Phase.ack:
                publish();
                phase = Phase.read;
                break;
        }
        g_app.schedule(next_sample(), &sample);
    }

private:
    alias log = Log!"gt911";
    enum Phase : ubyte { identify, read, ack }
    Phase phase;
    I2cBus bus;
    I2cOperation operation;
    ushort address;
    ubyte doorbell;
    TouchReport receive;
    MonoTime delegate() nothrow @nogc next_sample;
    ubyte[1 + 8 * max_contacts] report;
    bool failed;

    void publish()
    {
        TouchContact[max_contacts] contacts = void;
        uint count = report[0] & 0x0F;
        if (count > contacts.length)
            return;
        foreach (i; 0 .. count)
        {
            size_t p = 1 + 8 * i;
            contacts[i] = TouchContact(report[p], cast(ushort)(report[p + 1] | report[p + 2] << 8),
                                       cast(ushort)(report[p + 3] | report[p + 4] << 8));
        }
        receive(contacts[0 .. count]);
    }

    void sample(MonoTime) { submit(); }

    void submit()
    {
        static immutable ubyte[2] id_register = [0x81, 0x40];
        static immutable ubyte[3] status = [0x81, 0x4E, 0];
        I2cTransfer transfer;
        transfer.address = address;
        final switch (phase)
        {
            case Phase.identify:
                transfer.write_data = id_register[];
                transfer.read_data = report[0 .. 4];
                break;
            case Phase.read:
                transfer.write_data = status[0 .. 2];
                transfer.read_data = report[];
                break;
            case Phase.ack:
                transfer.write_data = status[];
                break;
        }
        operation.reset();
        if (!i2c_submit(bus, operation, transfer))
            retry();
    }

    void retry()
    {
        if (!failed)
            log.warning("GT911 transfer or identification failed");
        else if (identified)
        {
            log.warning("GT911 offline");
            identified = false;
            phase = Phase.identify;
            receive(null);
        }
        failed = true;
        g_app.schedule(getTime() + 250.msecs, &sample);
    }

    static bool completed(ref I2cOperation operation, I2cCallbackContext context)
    {
        auto device = cast(GT911*)operation.user_data;
        if (context == I2cCallbackContext.interrupt)
            return ring_from_isr(device.doorbell);
        ring(device.doorbell);
        return false;
    }
}
