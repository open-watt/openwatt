module driver.switches.ipq4018;

version (IPQ4018):

import urt.driver.ethernet : EthLinkInfo, EthSpeed;
import urt.driver.ipq4018.ess : ess_read, mac_full_duplex, mac_link_up, mac_speed_mask, mac_status_register;

nothrow @nogc:

bool poll_link(out EthLinkInfo info)
{
    bool up;
    foreach (i; 1 .. port_count)
    {
        const status = ess_read(mac_status_register(i));
        const speed = status & mac_speed_mask;
        if (!(status & mac_link_up) || speed > EthSpeed.max || (up && speed <= info.speed))
            continue;
        up = true;
        info = EthLinkInfo(cast(EthSpeed)speed, (status & mac_full_duplex) != 0);
    }
    return up;
}

private:

enum uint port_count = 6;
