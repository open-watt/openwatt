module manager.stats;

import urt.mem.pagepool;
import urt.mem.temp : tconcat;
import urt.si.quantity : Quantity;
import urt.si.unit : Percent;
import urt.string;
import urt.string.ascii : to_lower;
import urt.system;
import urt.time;

import manager;
import manager.component;
import manager.device;
import manager.element;
import manager.features : is_tiny;
import manager.system : node_id;

nothrow @nogc:


void create_system_device()
{
    ulong peer_id = node_id();
    if (!peer_id)
        return;
    DeviceBuilder builder = g_app.devices.create("system", peer_id);
    Device system = builder.device;
    Component mem = builder.component("mem");

    SystemInfo info = get_sysinfo();
    FormatId bytes = register_value_format!ulong();
    foreach (i, ref p; info.pools)
    {
        if (p.total == 0)
            continue;

        char[16] lowered;
        assert(p.name.length <= lowered.length, "pool name too long");
        Component pool = builder.component(mem, p.name.to_lower(lowered[0 .. p.name.length]));

        builder.constant(pool, "total", p.total).access = Access.read;
        _pools[i].used = metric(builder, pool, "used", bytes);
        _pools[i].low = metric(builder, pool, "low", bytes);
        _pools[i].high = metric(builder, pool, "high", bytes);
    }

    if (info.stack_size || info.stack_peak)
    {
        Component stack = builder.component(mem, "stack");
        if (info.stack_size)
            builder.constant(stack, "total", info.stack_size).access = Access.read;
        _stack_peak = metric(builder, stack, "peak", bytes);
    }

    static if (pages_counted)
    {
        Component pages = builder.component(mem, "pages");
        FormatId count = register_value_format!uint();
        assert(page_pool_num_categories() == _pages.length - 1, "the stats hold small, normal and heap");
        foreach (i, ref e; _pages)
        {
            ubyte category = i + 1 < _pages.length ? cast(ubyte)i : page_category_heap;
            Component c = builder.component(pages, category == page_category_heap ? "heap" : tconcat("p", page_payload_size(category)));
            e = PageElements(category, metric(builder, c, "live", count), metric(builder, c, "peak", count), metric(builder, c, "fails", count));
        }
    }

    static if (sync_stores_counted)
    {
        Component sync = builder.component(mem, "sync");
        _sync_stores.live = metric(builder, sync, "live", register_value_format!uint());
        _sync_stores.bytes = metric(builder, sync, "bytes", bytes);
    }

    Component cpu = builder.component("cpu");

    FormatId percent = register_value_format!Load();
    _cpu.load = metric(builder, cpu, "load", percent);
    _cpu.low = metric(builder, cpu, "low", percent);
    _cpu.high = metric(builder, cpu, "high", percent);

    builder.commit();
    system.notify(ComponentEvent.materialised);
    system.set_online(cast(void*)system, true);

    g_app.register_heartbeat_handler((MonoTime) { publish(); });
}


private:

alias Load = Quantity!(ubyte, Percent);

Element* metric(ref DeviceBuilder builder, Component parent, const(char)[] name, FormatId format)
{
    Element* e = builder.element(parent, name, format);
    e.access = Access.read;
    e.sampling_mode = SamplingMode.report;
    return e;
}

struct PoolElements
{
    Element* used;
    Element* low;
    Element* high;
}

struct CpuElements
{
    Element* load;
    Element* low;
    Element* high;
}

struct PageElements
{
    ubyte category;
    Element* live;
    Element* peak;
    Element* fails;
}

struct SyncStoreElements
{
    Element* live;
    Element* bytes;
}

enum bool pages_counted = __traits(compiles, page_pool_stats(0));
enum bool sync_stores_counted = !is_tiny;

__gshared PoolElements[MaxMemoryPools] _pools;
__gshared PageElements[3] _pages;   // small, normal, heap
static if (sync_stores_counted)
    __gshared SyncStoreElements _sync_stores;
__gshared CpuElements _cpu;
__gshared Element* _stack_peak;

void publish()
{
    PoolUsage[MaxMemoryPools] usage;
    sample_memory_usage(usage);
    ulong stack_size, stack_peak;
    get_stack_usage(stack_size, stack_peak);

    uint load = get_cpu_load();
    uint cpu_low, cpu_high;
    get_cpu_load_range(cpu_low, cpu_high);

    SysTime now = getSysTime();
    {
        auto beat = open_commit();
        _cpu.load.value(Load(cast(ubyte)load), now);
        _cpu.low.value(Load(cast(ubyte)cpu_low), now);
        _cpu.high.value(Load(cast(ubyte)cpu_high), now);
        if (_stack_peak)
            _stack_peak.value(stack_peak, now);
        foreach (i, ref u; usage)
        {
            PoolElements* e = &_pools[i];
            if (!e.used)
                continue;
            e.used.value(u.used, now);
            e.low.value(u.low, now);
            e.high.value(u.high, now);
        }
        static if (pages_counted)
        {
            foreach (ref e; _pages)
            {
                PagePoolStats s = page_pool_stats(e.category);
                e.live.value(s.pages_in_use, now);
                e.peak.value(s.high_water, now);
                e.fails.value(s.fail_count, now);
            }
        }
        static if (sync_stores_counted)
        {
            SyncStoreUsage sync = sync_store_usage();
            _sync_stores.live.value(sync.live, now);
            _sync_stores.bytes.value(ulong(sync.bytes), now);
        }
    }
}

version (unittest)
package void test_sync_store_stats()
{
    publish();
    Element* live = g_app.find_element("system.mem.sync.live");
    Element* bytes = g_app.find_element("system.mem.sync.bytes");
    uint idle = live.read!uint();
    ulong idle_bytes = bytes.read!ulong();

    Element e;
    e.format = register_value_format!uint();
    e.sync_arm();
    e.write_sample(1u);
    publish();
    assert(live.read!uint() == idle + 1 && bytes.read!ulong() > idle_bytes);

    static struct Watcher
    {
        uint updates;
        void count(ref const SampleUpdate) nothrow @nogc
        {
            ++updates;
        }
    }
    Watcher watcher;
    live.subscribe(&watcher.count);
    bytes.subscribe(&watcher.count);
    publish();
    assert(watcher.updates == 0);
    e.sync_disarm();
    e.teardown();
    publish();
    assert(watcher.updates == 2 && live.read!uint() == idle && bytes.read!ulong() == idle_bytes);
    live.unsubscribe(&watcher.count);
    bytes.unsubscribe(&watcher.count);

    // removal moves the last element into the freed slot
    Element[600] many;
    foreach (ref m; many)
    {
        m.format = register_value_format!uint();
        m.sync_arm();
        m.write_sample(1u);
    }
    many[0].retention(16);
    publish();
    assert(live.read!uint() == idle + 599);
    many[0].sync_disarm();
    many[0].teardown();
    publish();
    assert(live.read!uint() == idle + 599);
    many[1].retention(16);
    many[300].retention(16);
    publish();
    assert(live.read!uint() == idle + 597);
    foreach (ref m; many[1 .. $])
    {
        m.sync_disarm();
        m.teardown();
    }
    publish();
    assert(live.read!uint() == idle && bytes.read!ulong() == idle_bytes);
}
