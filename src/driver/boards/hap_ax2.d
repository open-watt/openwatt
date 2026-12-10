module driver.boards.hap_ax2;

version (HapAx2):

import urt.driver.ethernet : EthLinkInfo;
import urt.driver.qualcomm.ethernet : set_conduit_link;
import urt.driver.timer_queue : next_periodic_deadline;
import urt.time;

import manager : g_app;
import manager.plugin;

import driver.switches : ForwardingDomain;
import driver.switches.ipq6010 : init_switch = init, poll_link, switch_driver;

nothrow @nogc:

struct HapAx2Module
{
    mixin DeclareStaticModule!"board.hap_ax2";

    static void init() nothrow @nogc { _switch.service(getTime()); }
}

private:

struct SwitchService
{
    bool ready;

    void service(MonoTime scheduled) nothrow @nogc
    {
        if (!ready)
        {
            enum ports = switch_driver.ports;
            const ForwardingDomain[1] domains = [ForwardingDomain(ports, ports, ports, ports, false)];
            ready = init_switch() && switch_driver.configure(domains[]);
        }
        if (ready)
        {
            EthLinkInfo info;
            immutable up = poll_link(info);
            set_conduit_link(up, info);
        }
        immutable next = next_periodic_deadline(scheduled.ticks, msecs(ready ? 100 : 1000).ticks, getTime().ticks);
        g_app.schedule(MonoTime(next), &service);
    }
}

__gshared SwitchService _switch;
