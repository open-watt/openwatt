// Bench only. Keeps what the boot loader left in the random generator and the first two reads.
module driver.boards.rand_test;

version (HapAc2):

import core.volatile : volatileLoad;
import urt.crypto.random : crypto_random_bytes;
import urt.driver.qualcomm.gcc;
import urt.log : log_info;
import urt.mem.temp : tformat;
import urt.time;

import manager : g_app;

nothrow @nogc:

// The test image restarts when nobody has asked for the uptime lately.
__gshared MonoTime test_contact;

void bench_start()
{
    seed_entry();
    started = test_contact = getTime();
    g_app.schedule(started + seconds(1), &bench.tick);
}

void seed_entry()
{
    entry[0] = gcc(branch_ena_vote);
    entry[1] = gcc(0x13004);
    if (!(entry[1] & clock_off))
    {
        entry[2] = prng(0x004);
        entry[3] = prng(0x100);
        entry[4] = prng(0x104);
    }
    foreach (i; 0 .. 2)
    {
        const start = get_time();
        good[i] = crypto_random_bytes(cast(ubyte[])first[i][]).succeeded;
        took[i] = (get_time() - start).as!"nsecs";
    }
}

void seed_step()
{
    if (++ticks != 5)
        return;
    log_info("seed", tformat("entry vote {0,08x} halt {1,08x} status {2,08x} lfsr {3,08x} config {4,08x}", entry[0], entry[1], entry[2], entry[3], entry[4]));
    foreach (i; 0 .. 2)
    {
        const w = first[i];
        log_info("seed", tformat("first {0} ok {1} {2} ns {3,08x} {4,08x} {5,08x} {6,08x} {7,08x} {8,08x} {9,08x} {10,08x}", i, good[i], took[i], w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]));
    }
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
        seed_step();
        g_app.schedule(now + seconds(1), &tick);
    }
}

__gshared Bench bench;
__gshared MonoTime started;
__gshared uint ticks;
__gshared uint[5] entry;
__gshared uint[8][2] first;
__gshared long[2] took;
__gshared bool[2] good;

uint prng(uint offset) => volatileLoad(cast(uint*)(0x0002_2000 + offset));
