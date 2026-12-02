module driver.esp32.system;

version (Espressif):

import urt.driver.esp32.reset : idf_reset_reason;
import urt.driver.reset : ResetMark, reset_record_take;

import driver.system : ResetClass;

nothrow @nogc:


ulong unique_device_id()
{
    ubyte[8] mac = 0;
    if (esp_efuse_mac_get_default(mac.ptr) != 0)
        return 0;
    ulong id = 0;
    foreach (b; mac[0 .. 6])
        id = (id << 8) | b;

    import urt.hash : fnv1a64;
    ulong folded = fnv1a64(cast(const(ubyte)[])(&id)[0 .. 1]);
    return folded ? folded : id;
}
bool reboot_pending()
    => false;

// Why the chip came up. A restart that never reached the panic handler leaves no
// core dump, so without this a brownout and a clean reboot look identical.
const(char)[] reset_reason()
    => reset_entry().name;

ResetClass reset_class()
    => reset_entry().cls;

private:

struct ResetEntry
{
    string name;
    ResetClass cls;
}

enum idf_software_reset = 3;
enum idf_last_watchdog_reset = 7;

// IDF reports the reset mechanism. The retained mark records our intent.
immutable ResetEntry[16] reset_table = [
    { "unknown",            ResetClass.unknown },
    { "power-on",           ResetClass.power },
    { "external pin",       ResetClass.deliberate },
    { "unclassified software reset", ResetClass.unknown },
    { "panic",              ResetClass.crash },
    { "interrupt watchdog", ResetClass.crash },
    { "task watchdog",      ResetClass.crash },
    { "other watchdog",     ResetClass.crash },
    { "deep sleep wake",    ResetClass.deliberate },
    { "brownout",           ResetClass.power },
    { "sdio",               ResetClass.deliberate },
    { "usb",                ResetClass.deliberate },
    { "jtag",               ResetClass.deliberate },
    { "efuse error",        ResetClass.crash },
    { "power glitch",       ResetClass.power },
    { "cpu lockup",         ResetClass.crash },
];

ResetEntry reset_entry()
{
    immutable int raw = idf_reset_reason();
    immutable int r = raw > 0 && raw < reset_table.length ? raw : 0;
    ResetEntry entry = reset_table[r];
    ResetMark mark = reset_record_take();
    if (r == 0 || r == idf_software_reset || (r > idf_software_reset && r <= idf_last_watchdog_reset))
    {
        if (mark == ResetMark.suspected_oom)
            return ResetEntry("suspected OOM", ResetClass.crash);
        if (mark == ResetMark.crashed && entry.cls != ResetClass.crash)
            return ResetEntry("crash", ResetClass.crash);
        if (mark == ResetMark.deliberate && r == idf_software_reset)
            return ResetEntry("requested software reset", ResetClass.deliberate);
    }
    return entry;
}

extern (C) int esp_efuse_mac_get_default(ubyte* mac);
