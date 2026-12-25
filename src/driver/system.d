module driver.system;

public import urt.driver.ota : ImageId, OtaImage, ota_running_image, ota_accept_image, ota_previous_image, ota_revert;

enum ResetClass : ubyte
{
    unknown,
    power,          // the supply went away
    crash,          // panic, fault, watchdog
    deliberate,     // a reset we or the operator asked for
}

public import urt.driver.reset : has_download_mode, system_reset_to_bootloader;

version (MT7621) version (routerboot) version = RouterBootNetboot;
version (HapAc2) version (routerboot) version = RouterBootNetboot;
version (HapAx2) version (routerboot) version = RouterBootNetboot;

version (RouterBootNetboot) public import driver.boards.routerboot : has_netboot, netboot_command, boot_settings_busy;
else enum bool has_netboot = false;

version (Windows)        public import driver.windows.system;
else version (linux)     public import driver.linux.system;
else version (Espressif) public import driver.esp32.system;
else                     public import driver.baremetal.system;

version (linux)
    enum bool has_ota = true;
else version (fs_yaffs)
{
    public import driver.ota_routerboot : has_ota, ota_supported, ota_partition_size, ota_begin, ota_write, ota_finish, ota_abort;

    void ota_push_policy(uint commit_secs, uint watchdog_ms, uint max_fail) nothrow @nogc {}
}
else
{
    public import urt.driver.ota : has_ota, ota_supported, ota_partition_size, ota_begin, ota_write, ota_end, ota_abort;

    void ota_push_policy(uint commit_secs, uint watchdog_ms, uint max_fail) nothrow @nogc {}
}

alias OtaComplete = void delegate(int result) nothrow @nogc;

// Installs the received image and releases the handle. It may complete before returning or later.
version (fs_yaffs) {} else static if (has_ota)
void ota_finish(uint handle, OtaComplete complete) nothrow @nogc
{
    complete(ota_end(handle));
}

version (Windows) {}
else version (linux) {}
else
{
    void system_reboot() nothrow @nogc
    {
        import urt.driver.reset : ResetMark, has_system_reset, reset_record_mark, system_reset;
        import urt.log : log_notice;

        static if (has_netboot)
        {
            if (boot_settings_busy())
            {
                log_notice("system", "reboot refused while boot settings are being updated");
                return;
            }
        }
        reset_record_mark(ResetMark.deliberate);
        static if (has_system_reset)
            system_reset();
        else
            log_notice("system", "system_reboot: not implemented on this platform");
    }
}
