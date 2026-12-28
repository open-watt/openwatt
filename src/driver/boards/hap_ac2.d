module driver.boards.hap_ac2;

version (HapAc2):

import urt.driver.ethernet : EthLinkInfo;
import urt.driver.qualcomm.ethernet : set_conduit_link;
import urt.driver.timer_queue : next_periodic_deadline;
import urt.time;

import manager : g_app;
import manager.plugin;

import driver.switches : ForwardingDomain;
import driver.switches.ipq4018 : poll_link, switch_driver;

nothrow @nogc:

struct HapAc2Module
{
    mixin DeclareStaticModule!"board.hap_ac2";

    static void init() nothrow @nogc
    {
        import core.volatile : volatileStore;
        volatileStore(cast(uint*)0x0195_3000, 0u); // All five PHYs use PSGMII.
        _switch.service(getTime());
        version (wifi_radio)
            load_radios();
    }
}

private:

version (wifi_radio)
void load_radios()
{
    import driver.boards.routerboot : board_wlan_calibration, wlan_block_size, wlan_record_size;
    import urt.driver.ipq4018.firmware : board_data_length;
    import urt.driver.ipq4018.radio : num_radios, RadioImages;
    import urt.driver.ipq4018.wifi : wifi_hw_set_images;
    import urt.log : log_error;
    import urt.mem.alloc : alloc_array, free;

    static immutable firmware = cast(immutable(ubyte)[])import("firmware-5.bin");
    static immutable dictionary = cast(immutable(ubyte)[])import("lzor-dictionary.bin");
    static assert(dictionary.length == 1380 && wlan_block_size == board_data_length);
    auto workspace = alloc_array!ubyte(0x4000);
    if (!workspace.ptr)
    {
        log_error("wifi", "no memory for calibration");
        return;
    }
    scope (exit) free(workspace);
    foreach (ubyte port; 0 .. num_radios)
    {
        auto record = alloc_array!ubyte(wlan_record_size);
        if (!record.ptr)
        {
            log_error("wifi", "no memory for radio ", port);
            continue;
        }
        if (!board_wlan_calibration(port, dictionary, workspace, record[0 .. wlan_record_size]))
        {
            free(record);
            log_error("wifi", "invalid calibration for radio ", port);
            continue;
        }
        // The driver keeps both slices for subsequent radio restarts.
        wifi_hw_set_images(port, RadioImages(firmware, record[0 .. wlan_block_size], record[wlan_block_size .. $]));
    }
}

struct SwitchService
{
    nothrow @nogc:
    import urt.driver.ipq4018.psgmii : Calibration;
    Calibration calibration;
    bool ready;

    static bool configure_after_reset()
    {
        import urt.driver.ipq4018.ess : ess_read, ess_write, mac_status_register;
        import urt.driver.qualcomm.timer : GenericTimer;
        // RouterBOOT allocates the switch queues after the pointer load.
        ess_write(mac_status_register(0), 0x72);
        foreach (i; 0 .. 6)
        {
            ess_write(0x970 + 8 * i, i == 0 || i == 5 ? 0x1e44_4444 : 0x1e00_4444);
            ess_write(0x974 + 8 * i, 0x1c6);
        }
        const timer = GenericTimer.from_cpu();
        const start = timer.read();
        while (timer.read() - start < timer.ticks_at(1_000_000)) {}
        ess_write(mac_status_register(0), 0x7e);
        ess_write(0x30, ess_read(0x30) | 1);
        enum ports = switch_driver.ports;
        const ForwardingDomain[1] domain = [ForwardingDomain(ports, ports, ports, ports, false)];
        _switch.ready = switch_driver.configure(domain[]);
        return _switch.ready;
    }

    void service(MonoTime scheduled) nothrow @nogc
    {
        import urt.driver.ipq4018.datapath : switch_calibrated, set_calibrated_switch;
        if (!switch_calibrated())
        {
            ready = false;
            import urt.driver.qualcomm.timer : GenericTimer;
            const delay = calibration.advance(GenericTimer.from_cpu(), 5);
            if (delay)
            {
                g_app.schedule(getTime() + msecs(delay), &service);
                return;
            }
            set_calibrated_switch(&configure_after_reset);
            calibration = Calibration.init;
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
