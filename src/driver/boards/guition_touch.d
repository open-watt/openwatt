module driver.boards.guition_touch;

version (touch_gt911):
version (Guition4848S040):

import urt.driver.i2c : I2cBusConfig;
import urt.time : MonoTime, getTime, msecs;

import manager : EventPriority, register_doorbell;
import manager.plugin : DeclareStaticModule;

import driver.touch;
import driver.touch.gt911;

nothrow @nogc:

struct GuitionTouch
{
    mixin DeclareStaticModule!"board.guition4848s040.touch";
    static __gshared GuitionTouch module_state;
nothrow @nogc:

    MonoTime delegate(uint top, bool touching) nothrow @nogc sample_deadline;

    void init()
    {
        auto bell = register_doorbell(&complete, EventPriority.control);
        I2cBusConfig bus;
        bus.frequency = 400_000;
        bus.sda_gpio = 19;
        bus.scl_gpio = 45;
        bus.internal_pullups = true;
        if (!controller.open(0, bus, 0x5D, bell, &receive, &next_sample))
            log.error("Could not open touch I2C bus");
    }

    void deinit()
    {
        while (!controller.close())
            vTaskDelay(1);
        primary_touch.max_contacts = 0;
        touching = false;
        top = 0;
    }

private:
    static __gshared GT911 controller;
    uint top;
    bool touching;

    void receive(scope const(TouchContact)[] contacts)
    {
        primary_touch.max_contacts = controller.identified ? GT911.max_contacts : 0;
        touching = contacts.length != 0;
        top = touching ? contacts[0].y : 0;
        foreach (point; contacts)
            if (point.y < top)
                top = point.y;
        primary_touch.publish(contacts);
    }

    MonoTime next_sample()
    {
        return sample_deadline ? sample_deadline(top, touching) : getTime() + 16.msecs;
    }

    static void complete(MonoTime)
    {
        controller.service();
    }
}

private extern(C) void vTaskDelay(uint ticks);
