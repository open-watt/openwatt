module driver.boards.hap_ax2;

version (HapAx2):

import urt.driver.ethernet : EthLinkInfo;
import urt.driver.ipq6010.ethernet : set_conduit_address, set_conduit_link;
import urt.time;

import manager.plugin;

import driver.boards.hap_ax2_identity : board_base_mac;
import driver.switches : ForwardingDomain;
import driver.switches.ipq6010 : init_switch = init, poll_link, switch_driver;

nothrow @nogc:

struct HapAx2Module
{
    mixin DeclareStaticModule!"board.hap_ax2";

    static void init() nothrow @nogc
    {
        ubyte[6] address;
        if (board_base_mac(address))
            set_conduit_address(address);
        service_switch();
    }
    static void pre_update() nothrow @nogc { service_switch(); }
}

private:

__gshared MonoTime _next_poll;
__gshared bool _switch_ready;

void service_switch()
{
    immutable now = getTime();
    if (now < _next_poll)
        return;
    if (!_switch_ready)
    {
        _next_poll = now + msecs(1000);
        enum ports = switch_driver.ports;
        const ForwardingDomain[1] domains = [ForwardingDomain(ports, ports, ports, ports, false)];
        _switch_ready = init_switch() && switch_driver.configure(domains[]);
        if (!_switch_ready)
            return;
    }

    _next_poll = now + msecs(100);
    EthLinkInfo info;
    immutable up = poll_link(info);
    set_conduit_link(up, info);
}
