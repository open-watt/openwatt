module driver.baremetal.system;

import urt.driver.reset : ResetCause, ResetMark, has_reset_record, reset_cause, reset_record_take;

import driver.system : ResetClass;

nothrow @nogc:


ulong unique_device_id()
{
    version (Beken)
    {
        import urt.driver.bk7231.identity : chip_unique_id;
        return chip_unique_id();
    }
    else version (AmebaD)
    {
        import urt.driver.ameba.identity : chip_unique_id;
        return chip_unique_id();
    }
    else version (BK7258)
    {
        import urt.driver.bk7258.identity : chip_unique_id;
        return chip_unique_id();
    }
    else version (Bouffalo)
    {
        import urt.driver.bl_common.identity : chip_unique_id;
        return chip_unique_id();
    }
    else version (RP2)
    {
        import urt.driver.rp2.identity : chip_unique_id;
        return chip_unique_id();
    }
    else version (CH32)
    {
        import urt.driver.ch32.identity : chip_unique_id;
        return chip_unique_id();
    }
    else version (routerboot)
    {
        import driver.boards.routerboot : board_unique_id;
        return board_unique_id();
    }
    else version (STM32)
    {
        import urt.driver.stm32.identity : chip_unique_id;
        return chip_unique_id();
    }
    else
        return 0;
}

const(char)[] reset_reason()
{
    classify();
    return g_reason;
}

ResetClass reset_class()
{
    classify();
    return g_class;
}

bool reboot_pending()
    => false;


private:

__gshared ResetClass g_class;
__gshared const(char)[] g_reason;
__gshared bool g_classified;

// Read once: taking the record stamps this run as running.
void classify()
{
    if (g_classified)
        return;
    g_classified = true;
    ResetMark mark = reset_record_take();
    immutable ResetCause cause = reset_cause();
    immutable Classified observed = by_cause[cause];
    if (cause == ResetCause.pin || cause == ResetCause.brownout || cause == ResetCause.power_glitch || cause == ResetCause.debugger)
        return set_class(observed.cls, observed.reason);

    immutable bool watchdog = cause == ResetCause.watchdog || cause == ResetCause.independent_watchdog || cause == ResetCause.window_watchdog;
    if (observed.cls == ResetClass.crash && cause != ResetCause.crash && !watchdog)
        return set_class(observed.cls, observed.reason);

    static if (has_reset_record) final switch (mark)
    {
        case ResetMark.none:
            // Preserve the power-cycle gesture on boards that can only detect loss of the record.
            if (cause == ResetCause.unknown)
                return set_class(ResetClass.power, "unknown (reset record lost)");
            break;
        case ResetMark.deliberate:
            version (BK7231N) {}
            else if (watchdog)
                break;
            return set_class(ResetClass.deliberate, "requested software reset");
        case ResetMark.crashed:    return set_class(ResetClass.crash, "crash");
        case ResetMark.suspected_oom: return set_class(ResetClass.crash, "suspected OOM");
        case ResetMark.updated:    return set_class(ResetClass.deliberate, "firmware update");
        case ResetMark.running:
            if (cause == ResetCause.unknown)
                return set_class(ResetClass.crash, "unexpected reset");
            break;
    }
    set_class(observed.cls, observed.reason);
}

struct Classified
{
    ResetClass cls;
    string reason;
}

static immutable Classified[ResetCause.max + 1] by_cause = [
    ResetCause.unknown:              Classified(ResetClass.unknown, "unknown"),
    ResetCause.power:                Classified(ResetClass.power, "power-on"),
    ResetCause.pin:                  Classified(ResetClass.power, "reset pin"),
    ResetCause.software:             Classified(ResetClass.unknown, "unclassified software reset"),
    ResetCause.watchdog:             Classified(ResetClass.crash, "watchdog"),
    ResetCause.crash:                Classified(ResetClass.crash, "crash"),
    ResetCause.brownout:             Classified(ResetClass.power, "brownout"),
    ResetCause.power_glitch:         Classified(ResetClass.power, "power glitch"),
    ResetCause.debugger:             Classified(ResetClass.deliberate, "debugger reset"),
    ResetCause.independent_watchdog: Classified(ResetClass.crash, "independent watchdog"),
    ResetCause.window_watchdog:      Classified(ResetClass.crash, "window watchdog"),
    ResetCause.low_power_fault:      Classified(ResetClass.crash, "low-power security reset"),
    ResetCause.cpu_reset:            Classified(ResetClass.unknown, "CPU-only reset"),
    ResetCause.gpio_wake:            Classified(ResetClass.deliberate, "GPIO wake"),
    ResetCause.rtc_wake:             Classified(ResetClass.deliberate, "RTC wake"),
    ResetCause.invalid_instruction: Classified(ResetClass.crash, "undefined instruction"),
    ResetCause.instruction_fault:   Classified(ResetClass.crash, "instruction fetch fault"),
    ResetCause.data_fault:           Classified(ResetClass.crash, "data access fault"),
];

void set_class(ResetClass cls, const(char)[] reason)
{
    g_class = cls;
    g_reason = reason;
}
