// Bench only. The test image restarts when nobody has asked for the uptime lately.
module driver.boards.rand_test;

version (HapAc2):

import urt.time;

import manager : g_app;

nothrow @nogc:

__gshared MonoTime test_contact;

void bench_start()
{
    started = test_contact = getTime();
    g_app.schedule(started + seconds(1), &bench.tick);
}

private:

struct Bench
{
nothrow @nogc:
    void tick(MonoTime)
    {
        import driver.system : system_reboot;
        const now = getTime();
        if (now - test_contact > seconds(600) || now - started > seconds(4500))
            system_reboot();
        g_app.schedule(now + seconds(1), &tick);
    }
}

__gshared Bench bench;
__gshared MonoTime started;
