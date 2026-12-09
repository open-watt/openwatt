module driver.boards.hap_ac2;

version (HapAc2):

import urt.driver.ethernet : EthLinkInfo;
import urt.driver.qualcomm.ethernet : set_conduit_link;
import urt.driver.timer_queue : next_periodic_deadline;
import urt.time;

import manager : g_app;
import manager.plugin;

import driver.switches.ipq4018 : poll_link;

nothrow @nogc:

struct HapAc2Module
{
    mixin DeclareStaticModule!"board.hap_ac2";

    static void init() nothrow @nogc { _switch.service(getTime()); }
}

private:

struct SwitchService
{
    void service(MonoTime scheduled) nothrow @nogc
    {
        EthLinkInfo info;
        immutable up = poll_link(info);
        set_conduit_link(up, info);
        immutable next = next_periodic_deadline(scheduled.ticks, msecs(100).ticks, getTime().ticks);
        g_app.schedule(MonoTime(next), &service);
    }
}

__gshared SwitchService _switch;
