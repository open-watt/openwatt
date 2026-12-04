module driver.windows.system;

version (Windows):

import urt.log;

import driver.system : ResetClass;

nothrow @nogc:


void system_reboot()
{
    import core.stdc.stdlib : exit;
    log_notice("system", "system_reboot: exiting process");
    exit(0);
}

// computers carry a software identity (persisted node.id); no chip-burned id here
ulong unique_device_id() => 0;

// no reset-reason source on this platform
const(char)[] reset_reason() => null;
ResetClass reset_class() => ResetClass.unknown;

bool reboot_pending()
    => false;
