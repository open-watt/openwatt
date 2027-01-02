module apps.energy.meter;

version (energy):

import urt.si;
import urt.time : getSysTime, SysTime;
import urt.util : log2;

import apps.energy.model : BusType, MeterSign, is_multi_phase, reading_present;

import manager.component;
import manager.element : Element;

nothrow @nogc:


enum MeterField : ubyte
{
    voltage,
    inter_phase_voltage,
    current,
    power,
    reactive,
    apparent,
    power_factor,
    frequency,
    phase_angle,
    total_active,                   // signed net = import - export
    total_import_active,
    total_export_active,
    total_absolute_active,          // gross = import + export
    total_reactive,                 // signed net = inductive - capacitive
    total_inductive,                // q1 + q2
    total_capacitive,               // q3 + q4
    total_absolute_reactive,        // q1 + q2 + q3 + q4
    total_reactive_import,          // q1 + q4 (reactive while active import)
    total_reactive_export,          // q2 + q3 (reactive while active export)
    total_apparent,
    total_apparent_import,
    total_apparent_export,
}

enum FieldFlags : uint
{
    none = 0,
    basic = voltage | inter_phase_voltage | current | power,
    realtime = basic | reactive | apparent | power_factor | frequency | phase_angle,
    basic_cumulative = total_active | total_import_active | total_export_active,
    cumulative = basic_cumulative | total_absolute_active
               | total_reactive | total_inductive | total_capacitive | total_absolute_reactive
               | total_reactive_import | total_reactive_export
               | total_apparent | total_apparent_import | total_apparent_export,
//    demand = ,
    all = realtime | cumulative, //| demand,

    voltage = 1 << MeterField.voltage,
    inter_phase_voltage = 1 << MeterField.inter_phase_voltage,
    current = 1 << MeterField.current,
    power = 1 << MeterField.power,
    reactive = 1 << MeterField.reactive,
    apparent = 1 << MeterField.apparent,
    power_factor = 1 << MeterField.power_factor,
    frequency = 1 << MeterField.frequency,
    phase_angle = 1 << MeterField.phase_angle,
    total_active = 1 << MeterField.total_active,
    total_import_active = 1 << MeterField.total_import_active,
    total_export_active = 1 << MeterField.total_export_active,
    total_absolute_active = 1 << MeterField.total_absolute_active,
    total_reactive = 1 << MeterField.total_reactive,
    total_inductive = 1 << MeterField.total_inductive,
    total_capacitive = 1 << MeterField.total_capacitive,
    total_absolute_reactive = 1 << MeterField.total_absolute_reactive,
    total_reactive_import = 1 << MeterField.total_reactive_import,
    total_reactive_export = 1 << MeterField.total_reactive_export,
    total_apparent = 1 << MeterField.total_apparent,
    total_apparent_import = 1 << MeterField.total_apparent_import,
    total_apparent_export = 1 << MeterField.total_apparent_export,

    // TODO: demand meter?

    // advanced stuff:
    // phase?
    // thd?
    // ...
}

enum num_fields = MeterField.max + 1;
enum cumulative_fields = MeterField.total_active;

bool is_active_energy_field(MeterField field) pure
{
    switch (field)
    {
        case MeterField.total_active:
        case MeterField.total_import_active:
        case MeterField.total_export_active:
        case MeterField.total_absolute_active:
            return true;
        default:
            return false;
    }
}


enum Provenance : ubyte
{
    missing = 0,            // no data; value is NaN
    measured,               // direct read from a meter element
    synthesized,            // computed from primary measurements on the same meter (P=VI, P/Q/S triangle, etc.)
    quadrant_derived,       // cumulative reactive derived from q1..q4 elements
    inferred_sum,           // sum of adjacent values (unmetered bus)
    inferred_subtraction,   // parent minus other known children
    rogue,                  // unaccounted remainder at a metered bus/link
}

const(char)[] provenance_name(Provenance p) pure nothrow @nogc
{
    final switch (p)
    {
        case Provenance.missing:              return "missing";
        case Provenance.measured:             return "measured";
        case Provenance.synthesized:          return "synthesized";
        case Provenance.quadrant_derived:     return "quadrant-derived";
        case Provenance.inferred_sum:         return "inferred-sum";
        case Provenance.inferred_subtraction: return "inferred-subtraction";
        case Provenance.rogue:                return "rogue";
    }
}


alias MeterVolts = Quantity!(float, ScaledUnit(Volt));
alias MeterAmps = Quantity!(float, ScaledUnit(Ampere));
alias MeterWatts = Quantity!(float, ScaledUnit(Watt));

struct MeterData
{
nothrow @nogc:

    BusType type;
    FieldFlags fields;

    // Provenance is authoritative; fields is only a cheap summary.
    Provenance[4][num_fields] provenance;

    MeterVolts[4] voltage;              // Avg, L1-N, L2-N, L3-N
    MeterVolts[4] cross_phase_voltage;  // Avg, L1-L2, L2-L3, L3-L1
    MeterAmps[4] current;               // Sum, L1, L2, L3
    MeterWatts[4] active;               // Sum, L1, L2, L3

    float[4] reactive = 0;              // Sum, L1, L2, L3
    float[4] apparent = 0;              // Sum, L1, L2, L3
    float[4] pf = 0;                    // Avg, L1, L2, L3 (magnitude, always >= 0)
    float freq = 0;
    float[4] phase = 0;                 // Avg, L1, L2, L3 (degrees; signed by reactive)

    float[4] total_active = 0;              // signed net (= import - export)
    float[4] total_import_active = 0;
    float[4] total_export_active = 0;
    float[4] total_absolute_active = 0;     // gross (= import + export)

    float[4] total_reactive = 0;            // signed net (= inductive - capacitive)
    float[4] total_inductive = 0;           // q1 + q2
    float[4] total_capacitive = 0;          // q3 + q4
    float[4] total_absolute_reactive = 0;   // |q1|+|q2|+|q3|+|q4| (= inductive + capacitive)
    float[4] total_reactive_import = 0;     // q1 + q4
    float[4] total_reactive_export = 0;     // q2 + q3

    float[4] total_apparent = 0;
    float[4] total_apparent_import = 0;
    float[4] total_apparent_export = 0;

    bool has(MeterField field, ubyte phase = 0) const pure
        => provenance[field][phase] != Provenance.missing;

    Provenance source(MeterField field, ubyte phase = 0) const pure
        => provenance[field][phase];

    bool is_measured(MeterField field, ubyte phase = 0) const pure
        => provenance[field][phase] == Provenance.measured;

    bool is_inferred(MeterField field, ubyte phase = 0) const pure
    {
        Provenance p = provenance[field][phase];
        return p == Provenance.inferred_sum || p == Provenance.inferred_subtraction || p == Provenance.rogue;
    }

    ubyte phases_present(MeterField field) const pure
    {
        ubyte mask = 0;
        foreach (j; 0..4)
            if (provenance[field][j] != Provenance.missing)
                mask |= cast(ubyte)(1 << j);
        return mask;
    }

    void reset_to_missing() pure
    {
        fields = FieldFlags.none;
        foreach (i; 0..num_fields)
            provenance[i][] = Provenance.missing;
        foreach (j; 0..4)
        {
            voltage[j] = MeterVolts.nan;
            cross_phase_voltage[j] = MeterVolts.nan;
            current[j] = MeterAmps.nan;
            active[j] = MeterWatts.nan;
            reactive[j] = float.nan;
            apparent[j] = float.nan;
            pf[j] = float.nan;
            phase[j] = float.nan;
            total_active[j] = float.nan;
            total_import_active[j] = float.nan;
            total_export_active[j] = float.nan;
            total_absolute_active[j] = float.nan;
            total_reactive[j] = float.nan;
            total_inductive[j] = float.nan;
            total_capacitive[j] = float.nan;
            total_absolute_reactive[j] = float.nan;
            total_reactive_import[j] = float.nan;
            total_reactive_export[j] = float.nan;
            total_apparent[j] = float.nan;
            total_apparent_import[j] = float.nan;
            total_apparent_export[j] = float.nan;
        }
        freq = float.nan;
    }

    void mark(MeterField field, ubyte phase, Provenance prov) pure
    {
        provenance[field][phase] = prov;
        if (prov != Provenance.missing)
            fields |= cast(FieldFlags)(1 << field);
    }

    // Topology inference iterates fields generically.
    float read_value(MeterField field, ubyte phase = 0) const pure
    {
        final switch (field)
        {
            case MeterField.voltage:                 return voltage[phase].value;
            case MeterField.inter_phase_voltage:     return cross_phase_voltage[phase].value;
            case MeterField.current:                 return current[phase].value;
            case MeterField.power:                   return active[phase].value;
            case MeterField.reactive:                return reactive[phase];
            case MeterField.apparent:                return apparent[phase];
            case MeterField.power_factor:            return pf[phase];
            case MeterField.frequency:               return freq;
            case MeterField.phase_angle:             return this.phase[phase];
            case MeterField.total_active:            return total_active[phase];
            case MeterField.total_import_active:     return total_import_active[phase];
            case MeterField.total_export_active:     return total_export_active[phase];
            case MeterField.total_absolute_active:   return total_absolute_active[phase];
            case MeterField.total_reactive:          return total_reactive[phase];
            case MeterField.total_inductive:         return total_inductive[phase];
            case MeterField.total_capacitive:        return total_capacitive[phase];
            case MeterField.total_absolute_reactive: return total_absolute_reactive[phase];
            case MeterField.total_reactive_import:   return total_reactive_import[phase];
            case MeterField.total_reactive_export:   return total_reactive_export[phase];
            case MeterField.total_apparent:          return total_apparent[phase];
            case MeterField.total_apparent_import:   return total_apparent_import[phase];
            case MeterField.total_apparent_export:   return total_apparent_export[phase];
        }
    }

    void write_value(MeterField field, ubyte phase, float value) pure
    {
        final switch (field)
        {
            case MeterField.voltage:                 voltage[phase] = MeterVolts(value); break;
            case MeterField.inter_phase_voltage:     cross_phase_voltage[phase] = MeterVolts(value); break;
            case MeterField.current:                 current[phase] = MeterAmps(value); break;
            case MeterField.power:                   active[phase] = MeterWatts(value); break;
            case MeterField.reactive:                reactive[phase] = value; break;
            case MeterField.apparent:                apparent[phase] = value; break;
            case MeterField.power_factor:            pf[phase] = value; break;
            case MeterField.frequency:               freq = value; break;
            case MeterField.phase_angle:             this.phase[phase] = value; break;
            case MeterField.total_active:            total_active[phase] = value; break;
            case MeterField.total_import_active:     total_import_active[phase] = value; break;
            case MeterField.total_export_active:     total_export_active[phase] = value; break;
            case MeterField.total_absolute_active:   total_absolute_active[phase] = value; break;
            case MeterField.total_reactive:          total_reactive[phase] = value; break;
            case MeterField.total_inductive:         total_inductive[phase] = value; break;
            case MeterField.total_capacitive:        total_capacitive[phase] = value; break;
            case MeterField.total_absolute_reactive: total_absolute_reactive[phase] = value; break;
            case MeterField.total_reactive_import:   total_reactive_import[phase] = value; break;
            case MeterField.total_reactive_export:   total_reactive_export[phase] = value; break;
            case MeterField.total_apparent:          total_apparent[phase] = value; break;
            case MeterField.total_apparent_import:   total_apparent_import[phase] = value; break;
            case MeterField.total_apparent_export:   total_apparent_export[phase] = value; break;
        }
    }
}

static BusType get_meter_type(Component meter)
{
    import manager.element;

    if (!meter)
        return BusType.unknown;

    Element* e = meter.find_element("type");
    // TODO: this should compare to-lower!! (case-insensitive)
    switch (e ? e.text_value() : "")
    {
        case "dc":              return BusType.dc;
        case "single-phase":    return BusType.single_phase;
        case "split-phase":     return BusType.split_phase;
        case "three-phase":     return BusType.three_phase;
        case "delta":           return BusType.delta;
        default:                break;
    }
    return BusType.unknown;
}

// Whether the meter declares enough for get_port_meter_data to give this phase a current, present or not.
bool meter_reads_current(Component meter, ubyte phase)
{
    import urt.string.format : tconcat;

    const type = get_meter_type(meter);

    bool reads(const(char)[] field, bool averaged)
    {
        ubyte declared;
        foreach (j; 0 .. 4)
            if (meter.find_element(j == 0 ? field : tconcat(field, j)))
                declared |= 1 << j;
        if (declared & (1 << phase))
            return true;
        if (phase == 0)
            return declared && (averaged || !(configured_phases(type) & ~declared));
        return phase == 1 && type == BusType.single_phase && (declared & 1);
    }

    return reads("current", false) || (reads("power", false) && reads("voltage", true));
}

ubyte configured_phases(BusType type) pure
    => is_multi_phase(type) ? 0x0e : type == BusType.split_phase ? 0x06 : 0;

MeterData extract_phase(ref const MeterData raw, BusType type, ubyte meter_phase) pure
{
    MeterData r;
    r.reset_to_missing();
    r.type = type;

    // Slot 0 of the result is the phase being extracted (or the same slot if meter_phase==0)
    r.voltage[0] = raw.voltage[meter_phase];
    r.cross_phase_voltage[0] = raw.cross_phase_voltage[meter_phase];
    r.current[0] = raw.current[meter_phase];
    r.active[0] = raw.active[meter_phase];
    r.reactive[0] = raw.reactive[meter_phase];
    r.apparent[0] = raw.apparent[meter_phase];
    r.pf[0] = raw.pf[meter_phase];
    r.freq = raw.freq;
    r.phase[0] = raw.phase[meter_phase];
    r.total_active[0] = raw.total_active[meter_phase];
    r.total_import_active[0] = raw.total_import_active[meter_phase];
    r.total_export_active[0] = raw.total_export_active[meter_phase];
    r.total_absolute_active[0] = raw.total_absolute_active[meter_phase];
    r.total_reactive[0] = raw.total_reactive[meter_phase];
    r.total_inductive[0] = raw.total_inductive[meter_phase];
    r.total_capacitive[0] = raw.total_capacitive[meter_phase];
    r.total_absolute_reactive[0] = raw.total_absolute_reactive[meter_phase];
    r.total_reactive_import[0] = raw.total_reactive_import[meter_phase];
    r.total_reactive_export[0] = raw.total_reactive_export[meter_phase];
    r.total_apparent[0] = raw.total_apparent[meter_phase];
    r.total_apparent_import[0] = raw.total_apparent_import[meter_phase];
    r.total_apparent_export[0] = raw.total_apparent_export[meter_phase];

    foreach (i; 0..num_fields)
    {
        Provenance p = (i == MeterField.frequency)
            ? raw.provenance[i][0]
            : raw.provenance[i][meter_phase];
        r.provenance[i][0] = p;
        if (p != Provenance.missing)
            r.fields |= cast(FieldFlags)(1 << i);
    }

    if (is_multi_phase(r.type))
    {
        r.voltage[1..4] = raw.voltage[1..4];
        r.cross_phase_voltage[1..4] = raw.cross_phase_voltage[1..4];
        r.current[1..4] = raw.current[1..4];
        r.active[1..4] = raw.active[1..4];
        r.reactive[1..4] = raw.reactive[1..4];
        r.apparent[1..4] = raw.apparent[1..4];
        r.pf[1..4] = raw.pf[1..4];
        r.phase[1..4] = raw.phase[1..4];
        r.total_active[1..4] = raw.total_active[1..4];
        r.total_import_active[1..4] = raw.total_import_active[1..4];
        r.total_export_active[1..4] = raw.total_export_active[1..4];
        r.total_absolute_active[1..4] = raw.total_absolute_active[1..4];
        r.total_reactive[1..4] = raw.total_reactive[1..4];
        r.total_inductive[1..4] = raw.total_inductive[1..4];
        r.total_capacitive[1..4] = raw.total_capacitive[1..4];
        r.total_absolute_reactive[1..4] = raw.total_absolute_reactive[1..4];
        r.total_reactive_import[1..4] = raw.total_reactive_import[1..4];
        r.total_reactive_export[1..4] = raw.total_reactive_export[1..4];
        r.total_apparent[1..4] = raw.total_apparent[1..4];
        r.total_apparent_import[1..4] = raw.total_apparent_import[1..4];
        r.total_apparent_export[1..4] = raw.total_apparent_export[1..4];

        foreach (i; 0..num_fields)
        {
            foreach (j; 1..4)
            {
                r.provenance[i][j] = raw.provenance[i][j];
                if (raw.provenance[i][j] != Provenance.missing)
                    r.fields |= cast(FieldFlags)(1 << i);
            }
        }
    }

    return r;
}

double read_energy_counter(const(Element)* counter, SysTime now)
    => reading_present(counter, now) ? counter.scaled_value!KilowattHour() : double.nan;

MeterData get_port_meter_data(Component meter, ubyte meter_phase, MeterSign sign, FieldFlags fields = FieldFlags.all)
{
    MeterData raw = get_meter_data(meter, fields);
    BusType type = meter_phase != 0 ? BusType.single_phase : raw.type;
    MeterData data = extract_phase(raw, type, meter_phase);
    apply_meter_sign(data, sign);
    return data;
}

void apply_meter_sign(ref MeterData data, MeterSign sign) pure
{
    if (sign == MeterSign.normal)
        return;

    negate_field(data, MeterField.current);
    negate_field(data, MeterField.power);
    negate_field(data, MeterField.reactive);
    negate_field(data, MeterField.phase_angle);
    negate_field(data, MeterField.total_active);
    negate_field(data, MeterField.total_reactive);
    swap_fields(data, MeterField.total_import_active, MeterField.total_export_active);
    swap_fields(data, MeterField.total_reactive_import, MeterField.total_reactive_export);
    swap_fields(data, MeterField.total_apparent_import, MeterField.total_apparent_export);
    swap_fields(data, MeterField.total_inductive, MeterField.total_capacitive);
    rebuild_field_flags(data);
}

static MeterData get_meter_data(Component meter, FieldFlags fields = FieldFlags.all)
{
    import manager.element;
    import urt.string.format;
    import urt.math : sqrt, fabs, acos, PI;

    __gshared immutable string[num_fields] field_names = [
        "voltage",
        "ipv",      // inter-phase voltage
        "current",
        "power",
        "reactive",
        "apparent",
        "pf",
        "frequency",
        "phase",
        "net",
        "import",
        "export",
        "absolute",
        "net_reactive",
        "inductive",
        "capacitive",
        "absolute_reactive",
        "reactive_import",
        "reactive_export",
        "total_apparent",
        "apparent_import",
        "apparent_export",
    ];

    MeterData r;
    r.reset_to_missing();
    r.type = get_meter_type(meter);

    if (!meter)
        return r;

    const now = getSysTime();
    float*[num_fields] f = [
        cast(float*)r.voltage.ptr,
        cast(float*)r.cross_phase_voltage.ptr,
        cast(float*)r.current.ptr,
        cast(float*)r.active.ptr,
        r.reactive.ptr,
        r.apparent.ptr,
        r.pf.ptr,
        &r.freq,
        r.phase.ptr,
        r.total_active.ptr,
        r.total_import_active.ptr,
        r.total_export_active.ptr,
        r.total_absolute_active.ptr,
        r.total_reactive.ptr,
        r.total_inductive.ptr,
        r.total_capacitive.ptr,
        r.total_absolute_reactive.ptr,
        r.total_reactive_import.ptr,
        r.total_reactive_export.ptr,
        r.total_apparent.ptr,
        r.total_apparent_import.ptr,
        r.total_apparent_export.ptr,
    ];

    // Track element-read provenance locally while synthesis mutates r.
    ubyte[num_fields] present;

    bool need_calculate_system_pf;
    for (size_t i = 0, bit = 1; i < num_fields; ++i, bit <<= 1)
    {
        if ((fields & bit) == 0)
            continue;

        if (i == MeterField.frequency)
        {
            Element* e = meter.find_element(field_names[i]);
            if (reading_present(e, now))
            {
                double v = e.scaled_value!Hertz();
                if (v == v)
                {
                    r.freq = v;
                    r.mark(MeterField.frequency, 0, Provenance.measured);
                    present[i] = 1;
                }
            }
            continue;
        }

        ubyte values_present = 0;
        ubyte declared = 0;
        for (size_t j = 0; j < 4; ++j)
        {
            Element* e = meter.find_element(j == 0 ? field_names[i] : tconcat(field_names[i], j));
            if (e)
                declared |= 1 << j;
            if (reading_present(e, now))
            {
                double v = is_active_energy_field(cast(MeterField)i)
                         ? e.scaled_value!KilowattHour()
                         : e.normalised_value();
                if (v == v)
                {
                    f[i][j] = v;
                    values_present |= 1 << j;
                    r.mark(cast(MeterField)i, cast(ubyte)j, Provenance.measured);
                }
            }
        }
        if (values_present == 0)
            continue;

        present[i] = values_present;

        if (r.type == BusType.split_phase)
        {
            // a little more complicated to integrate L-L loads...
            // TODO:
        }

        if ((values_present & 1) == 0)
        {
            const required_phases = configured_phases(r.type) | (declared & 0x0e);
            if (i == MeterField.power_factor)
                need_calculate_system_pf = true;
            else if (hasAvg(i) || values_present == required_phases)
            {
                int contrib = 0;
                float sum = 0;
                for (size_t j = 1; j < 4; ++j)
                {
                    if (values_present & (1 << j))
                    {
                        sum += f[i][j];
                        if (f[i][j] >= 1)
                            ++contrib;
                    }
                }
                // voltages/pf get averaged across contributing phases; everything else sums
                if (hasAvg(i) && contrib > 0)
                    f[i][0] = sum / contrib;
                else
                    f[i][0] = sum;
                present[i] |= 1;
                r.mark(cast(MeterField)i, 0, Provenance.synthesized);
            }
        }

        // single-phase meter that only reported a system total: project to L1
        if ((values_present & 3) == 1 && r.type == BusType.single_phase)
        {
            f[i][1] = f[i][0];
            present[i] |= 2;
            r.mark(cast(MeterField)i, 1, Provenance.synthesized);
        }
    }

    float[4] q = 0;
    ubyte q_present;
    if (fields & (FieldFlags.total_inductive | FieldFlags.total_capacitive | FieldFlags.total_absolute_reactive
                  | FieldFlags.total_reactive | FieldFlags.total_reactive_import | FieldFlags.total_reactive_export))
    {
        static immutable string[4] q_names = ["q1", "q2", "q3", "q4"];
        foreach (n; 0..4)
        {
            Element* e = meter.find_element(q_names[n]);
            if (reading_present(e, now))
            {
                double v = e.normalised_value();
                if (v == v)
                {
                    q[n] = v;
                    q_present |= 1 << n;
                }
            }
        }
    }

    enum primary_fields = FieldFlags.voltage | FieldFlags.current | FieldFlags.power;

    // Normalise PF: -1 is the "invalid" sentinel; otherwise treat the value as magnitude
    // (direction is conveyed by the sign of active power, not by PF).
    foreach (i; 0..4)
    {
        if (r.pf[i] == -1)
        {
            r.pf[i] = float.nan;
            present[MeterField.power_factor] &= ~cast(ubyte)(1 << i);
            r.provenance[MeterField.power_factor][i] = Provenance.missing;
        }
        else if (r.pf[i] < 0)
            r.pf[i] = -r.pf[i];
    }
    if (r.phases_present(MeterField.power_factor) == 0)
        r.fields &= ~FieldFlags.power_factor;

    if (r.type == BusType.dc)
    {
        if ((r.fields & primary_fields) == (FieldFlags.voltage | FieldFlags.current))
        {
            foreach (i; 0..4)
            {
                r.active[i] = r.voltage[i] * r.current[i];
                if (r.has(MeterField.voltage, cast(ubyte)i) && r.has(MeterField.current, cast(ubyte)i))
                    r.mark(MeterField.power, cast(ubyte)i, Provenance.synthesized);
            }
        }
        else if ((r.fields & primary_fields) == (FieldFlags.voltage | FieldFlags.power))
        {
            foreach (i; 0..4)
            {
                if (r.voltage[i] == MeterVolts(0))
                    r.current[i] = MeterAmps(0);
                else
                    r.current[i] = r.active[i] / r.voltage[i];
                if (r.has(MeterField.voltage, cast(ubyte)i) && r.has(MeterField.power, cast(ubyte)i))
                    r.mark(MeterField.current, cast(ubyte)i, Provenance.synthesized);
            }
        }
        else if ((r.fields & primary_fields) == (FieldFlags.current | FieldFlags.power))
        {
            foreach (i; 0..4)
            {
                if (r.current[i] == MeterAmps(0))
                    r.voltage[i] = MeterVolts(0);
                else
                    r.voltage[i] = MeterVolts(r.active[i] / r.current[i]);
                if (r.has(MeterField.current, cast(ubyte)i) && r.has(MeterField.power, cast(ubyte)i))
                    r.mark(MeterField.voltage, cast(ubyte)i, Provenance.synthesized);
            }
        }
    }
    else
    {
        if ((r.fields & (FieldFlags.voltage | FieldFlags.current)) == (FieldFlags.voltage | FieldFlags.current))
        {
            // S must exist before the P/Q/S triangle can complete sparse meters.
            foreach (i; 0..4)
            {
                const bool vi_present = r.has(MeterField.voltage, cast(ubyte)i) && r.has(MeterField.current, cast(ubyte)i);
                if (!vi_present)
                    continue;
                if (!r.has(MeterField.apparent, cast(ubyte)i))
                {
                    r.apparent[i] = r.voltage[i].value * r.current[i].value;
                    r.mark(MeterField.apparent, cast(ubyte)i, Provenance.synthesized);
                }
                if (!r.has(MeterField.power, cast(ubyte)i) && r.has(MeterField.power_factor, cast(ubyte)i))
                {
                    r.active[i].value = r.apparent[i] * r.pf[i];
                    r.mark(MeterField.power, cast(ubyte)i, Provenance.synthesized);
                }
            }
        }
        else if ((r.fields & primary_fields) == (FieldFlags.voltage | FieldFlags.power))
        {
            const bool has_pf = (r.fields & FieldFlags.power_factor) != 0;
            foreach (i; 0..4)
            {
                if (r.voltage[i] == MeterVolts(0))
                    r.current[i] = MeterAmps(0);
                else if (has_pf && r.pf[i] > 0)
                    r.current[i].value = r.active[i].value / (r.voltage[i].value * r.pf[i]);
                else
                    r.current[i].value = r.active[i].value / r.voltage[i].value; // assumes unity PF
                if (r.has(MeterField.voltage, cast(ubyte)i) && r.has(MeterField.power, cast(ubyte)i))
                    r.mark(MeterField.current, cast(ubyte)i, Provenance.synthesized);
            }
        }
        else if ((r.fields & primary_fields) == (FieldFlags.current | FieldFlags.power))
        {
            const bool has_s = (r.fields & FieldFlags.apparent) != 0;
            foreach (i; 0..4)
            {
                if (r.current[i] == MeterAmps(0))
                    r.voltage[i] = MeterVolts(0);
                else if (has_s)
                    r.voltage[i] = MeterWatts(r.apparent[i]) / r.current[i]; // V = VA/I
                else
                    r.voltage[i] = r.active[i] / r.current[i]; // V = P/I (assuming PF=1)
                if (r.has(MeterField.current, cast(ubyte)i) && r.has(MeterField.power, cast(ubyte)i))
                    r.mark(MeterField.voltage, cast(ubyte)i, Provenance.synthesized);
            }
        }
    }

    {
        const bool have_p = (r.fields & FieldFlags.power) != 0;
        const bool have_q = (r.fields & FieldFlags.reactive) != 0;
        const bool have_s = (r.fields & FieldFlags.apparent) != 0;
        const bool have_pf = (r.fields & FieldFlags.power_factor) != 0;

        if (have_p && have_q && !have_s)
        {
            foreach (i; 0..4)
            {
                float p = r.active[i].value;
                r.apparent[i] = sqrt(p*p + r.reactive[i]*r.reactive[i]);
                if (r.has(MeterField.power, cast(ubyte)i) && r.has(MeterField.reactive, cast(ubyte)i))
                    r.mark(MeterField.apparent, cast(ubyte)i, Provenance.synthesized);
            }
        }
        else if (have_p && have_pf && !have_s)
        {
            foreach (i; 0..4)
            {
                float p = r.active[i].value;
                r.apparent[i] = r.pf[i] > 0 ? fabs(p) / r.pf[i] : 0;
                if (r.has(MeterField.power, cast(ubyte)i) && r.has(MeterField.power_factor, cast(ubyte)i))
                    r.mark(MeterField.apparent, cast(ubyte)i, Provenance.synthesized);
            }
        }

        const bool s_now = (r.fields & FieldFlags.apparent) != 0;
        if (have_p && s_now && !have_q)
        {
            // Sign of Q is unknowable without phase info; assume capacitive (negative var),
            // matching long-standing meter convention here.
            foreach (i; 0..4)
            {
                float p = r.active[i].value;
                float s = r.apparent[i];
                float q_mag = s*s - p*p;
                r.reactive[i] = q_mag > 0 ? -cast(float)sqrt(q_mag) : 0;
                if (r.has(MeterField.power, cast(ubyte)i) && r.has(MeterField.apparent, cast(ubyte)i))
                    r.mark(MeterField.reactive, cast(ubyte)i, Provenance.synthesized);
            }
        }

        if (have_p && s_now && !have_pf)
        {
            foreach (i; 0..4)
            {
                float p = r.active[i].value;
                float s = r.apparent[i];
                r.pf[i] = s > 0 ? fabs(p) / s : (p != 0 ? 1 : 0);
                if (r.has(MeterField.power, cast(ubyte)i) && r.has(MeterField.apparent, cast(ubyte)i))
                    r.mark(MeterField.power_factor, cast(ubyte)i, Provenance.synthesized);
            }
        }
    }

    if (need_calculate_system_pf && (r.fields & FieldFlags.apparent))
    {
        r.pf[0] = r.apparent[0] > 0 ? fabs(r.active[0].value) / r.apparent[0] : 0;
        if (r.has(MeterField.power, 0) && r.has(MeterField.apparent, 0))
            r.mark(MeterField.power_factor, 0, Provenance.synthesized);
    }

    // Reactive sign distinguishes inductive and capacitive phase angles.
    if (r.fields & FieldFlags.power_factor)
    {
        foreach (i; 0..4)
        {
            if (present[MeterField.phase_angle] & (1 << i))
                continue;
            if (!(present[MeterField.power_factor] & (1 << i)))
                continue;
            if (r.pf[i] <= 0 || r.pf[i] > 1)
                continue;
            float phi = cast(float)(acos(r.pf[i]) * (180.0/PI));
            if (r.reactive[i] < 0)
                phi = -phi;
            r.phase[i] = phi;
            present[MeterField.phase_angle] |= 1 << i;
            r.mark(MeterField.phase_angle, cast(ubyte)i, Provenance.synthesized);
        }
    }

    {
        const bool have_imp = (r.fields & FieldFlags.total_import_active) != 0;
        const bool have_exp = (r.fields & FieldFlags.total_export_active) != 0;
        const bool have_net = (r.fields & FieldFlags.total_active) != 0;
        const bool have_abs = (r.fields & FieldFlags.total_absolute_active) != 0;

        if (have_imp && have_exp)
        {
            const ubyte pm = present[MeterField.total_import_active] & present[MeterField.total_export_active];
            if (pm)
            {
                if (!have_net)
                {
                    foreach (i; 0..4) if (pm & (1 << i))
                    {
                        r.total_active[i] = r.total_import_active[i] - r.total_export_active[i];
                        r.mark(MeterField.total_active, cast(ubyte)i, Provenance.synthesized);
                        present[MeterField.total_active] |= cast(ubyte)(1 << i);
                    }
                }
                if (!have_abs)
                {
                    foreach (i; 0..4) if (pm & (1 << i))
                    {
                        r.total_absolute_active[i] = r.total_import_active[i] + r.total_export_active[i];
                        r.mark(MeterField.total_absolute_active, cast(ubyte)i, Provenance.synthesized);
                        present[MeterField.total_absolute_active] |= cast(ubyte)(1 << i);
                    }
                }
            }
        }
        else if (have_net && have_abs)
        {
            const ubyte pm = present[MeterField.total_active] & present[MeterField.total_absolute_active];
            if (pm)
            {
                if (!have_imp)
                {
                    foreach (i; 0..4) if (pm & (1 << i))
                    {
                        r.total_import_active[i] = (r.total_active[i] + r.total_absolute_active[i]) * 0.5f;
                        r.mark(MeterField.total_import_active, cast(ubyte)i, Provenance.synthesized);
                        present[MeterField.total_import_active] |= cast(ubyte)(1 << i);
                    }
                }
                if (!have_exp)
                {
                    foreach (i; 0..4) if (pm & (1 << i))
                    {
                        r.total_export_active[i] = (r.total_absolute_active[i] - r.total_active[i]) * 0.5f;
                        r.mark(MeterField.total_export_active, cast(ubyte)i, Provenance.synthesized);
                        present[MeterField.total_export_active] |= cast(ubyte)(1 << i);
                    }
                }
            }
        }
    }

    if (q_present == 0x0F)
    {
        const float ind = q[0] + q[1];
        const float cap = q[2] + q[3];
        const float imp = q[0] + q[3];
        const float exp = q[1] + q[2];
        if (!(r.fields & FieldFlags.total_inductive))
        {
            r.total_inductive[0] = ind;
            r.mark(MeterField.total_inductive, 0, Provenance.quadrant_derived);
            present[MeterField.total_inductive] |= 1;
        }
        if (!(r.fields & FieldFlags.total_capacitive))
        {
            r.total_capacitive[0] = cap;
            r.mark(MeterField.total_capacitive, 0, Provenance.quadrant_derived);
            present[MeterField.total_capacitive] |= 1;
        }
        if (!(r.fields & FieldFlags.total_reactive_import))
        {
            r.total_reactive_import[0] = imp;
            r.mark(MeterField.total_reactive_import, 0, Provenance.quadrant_derived);
            present[MeterField.total_reactive_import] |= 1;
        }
        if (!(r.fields & FieldFlags.total_reactive_export))
        {
            r.total_reactive_export[0] = exp;
            r.mark(MeterField.total_reactive_export, 0, Provenance.quadrant_derived);
            present[MeterField.total_reactive_export] |= 1;
        }
        if (!(r.fields & FieldFlags.total_reactive))
        {
            r.total_reactive[0] = ind - cap;
            r.mark(MeterField.total_reactive, 0, Provenance.quadrant_derived);
            present[MeterField.total_reactive] |= 1;
        }
        if (!(r.fields & FieldFlags.total_absolute_reactive))
        {
            r.total_absolute_reactive[0] = ind + cap;
            r.mark(MeterField.total_absolute_reactive, 0, Provenance.quadrant_derived);
            present[MeterField.total_absolute_reactive] |= 1;
        }
    }

    if ((r.fields & FieldFlags.total_inductive) && (r.fields & FieldFlags.total_capacitive))
    {
        const ubyte pm = present[MeterField.total_inductive] & present[MeterField.total_capacitive];
        if (pm)
        {
            if (!(r.fields & FieldFlags.total_reactive))
            {
                foreach (i; 0..4) if (pm & (1 << i))
                {
                    r.total_reactive[i] = r.total_inductive[i] - r.total_capacitive[i];
                    r.mark(MeterField.total_reactive, cast(ubyte)i, Provenance.synthesized);
                    present[MeterField.total_reactive] |= cast(ubyte)(1 << i);
                }
            }
            if (!(r.fields & FieldFlags.total_absolute_reactive))
            {
                foreach (i; 0..4) if (pm & (1 << i))
                {
                    r.total_absolute_reactive[i] = r.total_inductive[i] + r.total_capacitive[i];
                    r.mark(MeterField.total_absolute_reactive, cast(ubyte)i, Provenance.synthesized);
                    present[MeterField.total_absolute_reactive] |= cast(ubyte)(1 << i);
                }
            }
        }
    }
    else if ((r.fields & FieldFlags.total_reactive) && (r.fields & FieldFlags.total_absolute_reactive))
    {
        const ubyte pm = present[MeterField.total_reactive] & present[MeterField.total_absolute_reactive];
        if (pm)
        {
            if (!(r.fields & FieldFlags.total_inductive))
            {
                foreach (i; 0..4) if (pm & (1 << i))
                {
                    r.total_inductive[i] = (r.total_reactive[i] + r.total_absolute_reactive[i]) * 0.5f;
                    r.mark(MeterField.total_inductive, cast(ubyte)i, Provenance.synthesized);
                    present[MeterField.total_inductive] |= cast(ubyte)(1 << i);
                }
            }
            if (!(r.fields & FieldFlags.total_capacitive))
            {
                foreach (i; 0..4) if (pm & (1 << i))
                {
                    r.total_capacitive[i] = (r.total_absolute_reactive[i] - r.total_reactive[i]) * 0.5f;
                    r.mark(MeterField.total_capacitive, cast(ubyte)i, Provenance.synthesized);
                    present[MeterField.total_capacitive] |= cast(ubyte)(1 << i);
                }
            }
        }
    }

    if ((r.fields & FieldFlags.total_reactive_import) && (r.fields & FieldFlags.total_reactive_export)
        && !(r.fields & FieldFlags.total_absolute_reactive))
    {
        const ubyte pm = present[MeterField.total_reactive_import] & present[MeterField.total_reactive_export];
        if (pm)
        {
            foreach (i; 0..4) if (pm & (1 << i))
            {
                r.total_absolute_reactive[i] = r.total_reactive_import[i] + r.total_reactive_export[i];
                r.mark(MeterField.total_absolute_reactive, cast(ubyte)i, Provenance.synthesized);
                present[MeterField.total_absolute_reactive] |= cast(ubyte)(1 << i);
            }
        }
    }

    if ((r.fields & FieldFlags.total_apparent_import) && (r.fields & FieldFlags.total_apparent_export)
        && !(r.fields & FieldFlags.total_apparent))
    {
        const ubyte pm = present[MeterField.total_apparent_import] & present[MeterField.total_apparent_export];
        if (pm)
        {
            foreach (i; 0..4) if (pm & (1 << i))
            {
                r.total_apparent[i] = r.total_apparent_import[i] + r.total_apparent_export[i];
                r.mark(MeterField.total_apparent, cast(ubyte)i, Provenance.synthesized);
                present[MeterField.total_apparent] |= cast(ubyte)(1 << i);
            }
        }
    }

    if (r.type != BusType.dc)
    {
        import urt.log;
        const float v = r.voltage[0].value;
        if (v > 260)
            writeWarning("High voltage detected on meter ", meter.id, ": ", r.voltage[0]);
        else if (v > 40 && v < 80)  // >40 floor: 0V means the meter is offline, not a brownout
            writeWarning("Low voltage detected on meter ", meter.id, ": ", r.voltage[0]);
    }

    return r;
}


private:

void negate_field(ref MeterData data, MeterField field) pure
{
    foreach (phase; 0..4)
        if (data.has(field, cast(ubyte)phase))
            data.write_value(field, cast(ubyte)phase, -data.read_value(field, cast(ubyte)phase));
}

void swap_fields(ref MeterData data, MeterField a, MeterField b) pure
{
    foreach (phase; 0..4)
    {
        float av = data.read_value(a, cast(ubyte)phase);
        float bv = data.read_value(b, cast(ubyte)phase);
        Provenance ap = data.provenance[a][phase];
        Provenance bp = data.provenance[b][phase];
        data.write_value(a, cast(ubyte)phase, bv);
        data.write_value(b, cast(ubyte)phase, av);
        data.provenance[a][phase] = bp;
        data.provenance[b][phase] = ap;
    }
}

void rebuild_field_flags(ref MeterData data) pure
{
    data.fields = FieldFlags.none;
    foreach (i; 0..num_fields)
        foreach (phase; 0..4)
            if (data.provenance[i][phase] != Provenance.missing)
            {
                data.fields |= cast(FieldFlags)(1 << i);
                break;
            }
}

bool hasAvg(size_t field)
{
    if (field == MeterField.voltage || field == MeterField.inter_phase_voltage || field == MeterField.power_factor)
        return true;
    return false;
}


unittest
{
    import urt.mem : free;
    import urt.time : seconds;

    import manager.device : Device, DeviceTable;
    import manager.element : Element, SamplingMode, register_value_format;

    MeterData data;
    data.reset_to_missing();
    data.write_value(MeterField.power, 0, 123.0f);
    data.mark(MeterField.power, 0, Provenance.measured);
    data.write_value(MeterField.total_active, 0, 10.0f);
    data.mark(MeterField.total_active, 0, Provenance.measured);
    data.write_value(MeterField.total_import_active, 0, 10.0f);
    data.mark(MeterField.total_import_active, 0, Provenance.measured);

    apply_meter_sign(data, MeterSign.inverted);

    assert(data.active[0].value == -123.0f);
    assert(data.total_active[0] == -10.0f);
    assert(!data.has(MeterField.total_import_active));
    assert(data.has(MeterField.total_export_active));
    assert(data.total_export_active[0] == 10.0f);
    assert(!(data.fields & FieldFlags.total_import_active));
    assert(data.fields & FieldFlags.total_export_active);

    DeviceTable devices;
    auto builder = devices.create("unseen-meter");
    Device device = builder.device;
    Component meter = builder.component("meter", "EnergyMeter");
    Element* power = builder.element(meter, "power", register_value_format!MeterWatts());
    alias MeterFrequency = Quantity!(float, Hertz);
    Element* frequency = builder.element(meter, "frequency", register_value_format!MeterFrequency());
    builder.element(meter, "import", register_value_format!(Quantity!(float, KilowattHour))());
    static immutable string[4] quadrants = ["q1", "q2", "q3", "q4"];
    Element*[4] reactive;
    foreach (i, name; quadrants)
    {
        reactive[i] = builder.element(meter, name, register_value_format!float());
        reactive[i].sampling_mode = SamplingMode.poll;
    }
    builder.commit();
    scope(exit) free(device);

    data = get_meter_data(meter);
    assert(!data.has(MeterField.power));
    assert(!data.has(MeterField.frequency));
    assert(!data.has(MeterField.total_import_active));
    assert(!data.has(MeterField.total_reactive));

    power.sampling_mode = SamplingMode.poll;
    frequency.sampling_mode = SamplingMode.poll;
    const stale = getSysTime() - seconds(300);
    power.value(MeterWatts(123), stale);
    frequency.value(MeterFrequency(50), stale);
    foreach (e; reactive)
        e.value(10.0f, stale);

    int source;
    device.set_online(&source, false);
    assert(!get_meter_data(meter).has(MeterField.power));
    device.set_online(&source, true);
    data = get_meter_data(meter);
    assert(!data.has(MeterField.power));
    assert(!data.has(MeterField.frequency));
    assert(!data.has(MeterField.total_reactive));

    power.value(MeterWatts(0));
    frequency.value(MeterFrequency(50));
    foreach (e; reactive)
        e.value(10.0f);
    data = get_meter_data(meter);
    assert(data.has(MeterField.frequency));
    assert(data.source(MeterField.total_reactive) == Provenance.quadrant_derived);
    assert(data.source(MeterField.power) == Provenance.measured);
    assert(data.active[0].value == 0);

    builder = device.edit();
    Element* type = builder.element(meter, "type", register_value_format!string());
    type.value("three-phase");
    Element* power1 = builder.element(meter, "power1", register_value_format!MeterWatts());
    Element* power2 = builder.element(meter, "power2", register_value_format!MeterWatts());
    Element* power3 = builder.element(meter, "power3", register_value_format!MeterWatts());
    builder.commit();
    power.last_update = stale;
    power1.value(MeterWatts(10));
    power2.sampling_mode = SamplingMode.poll;
    power2.value(MeterWatts(20), stale);
    power3.value(MeterWatts(30));

    data = get_meter_data(meter);
    assert(!data.has(MeterField.power));
    assert(data.is_measured(MeterField.power, 1) && data.active[1].value == 10);
    assert(data.is_measured(MeterField.power, 3) && data.active[3].value == 30);
    power.value(MeterWatts(900));
    assert(get_meter_data(meter).active[0].value == 900);

    power.last_update = stale;
    power2.value(MeterWatts(20));
    data = get_meter_data(meter);
    assert(data.source(MeterField.power) == Provenance.synthesized && data.active[0].value == 60);

    builder = device.edit();
    Element* apparent1 = builder.element(meter, "apparent1", register_value_format!float());
    Element* voltage1 = builder.element(meter, "voltage1", register_value_format!MeterVolts());
    Element* voltage2 = builder.element(meter, "voltage2", register_value_format!MeterVolts());
    builder.commit();
    apparent1.value(55.0f);
    voltage1.value(MeterVolts(230));
    voltage2.sampling_mode = SamplingMode.poll;
    voltage2.value(MeterVolts(240), stale);

    data = get_meter_data(meter);
    assert(!data.has(MeterField.apparent));
    assert(data.is_measured(MeterField.apparent, 1) && data.apparent[1] == 55);
    assert(data.source(MeterField.voltage) == Provenance.synthesized && data.voltage[0].value == 230);

    type.value("single-phase");
    power1.sampling_mode = SamplingMode.poll;
    power1.last_update = stale;
    power.value(MeterWatts(900));
    data = get_meter_data(meter);
    assert(data.source(MeterField.power, 1) == Provenance.synthesized && data.active[1].value == 900);
}
