module protocol.tesla.vehicle_device;

import urt.si.unit;
import urt.string;
import urt.time : SysTime;

import manager;
import manager.component;
import manager.device;
import manager.element;
import manager.series;

version (http_client)
{
    import urt.format.json;
    import urt.mem;
    import urt.time : dur, getTime, MonoTime;

    import protocol.http;
    import protocol.http.message;
}

nothrow @nogc:


void register_vehicle_formats()
{
    vehicle_formats[Format.text] = register_value_format!String();
    vehicle_formats[Format.flag] = register_value_format!bool();
    vehicle_formats[Format.time] = register_value_format!SysTime();
    foreach (i, unit; integer_units)
        vehicle_formats[Format.integer + i] = register_format(DataFormat(ValueType.s32, SeriesKind.held, unit));
    foreach (i, unit; number_units)
        vehicle_formats[Format.number + i] = register_format(DataFormat(ValueType.f32, SeriesKind.held, unit));
}

Device vehicle_for(const(char)[] vin)
{
    DeviceBuilder builder = g_app.devices.open(vin);
    Device vehicle = builder.device;

    bool changed = builder.created || vehicle.template_[] != "Vehicle";
    vehicle.template_ = StringLit!"Vehicle";
    changed = materialise_vehicle(builder, vin, changed);
    builder.commit();
    if (changed)
    {
        vehicle.notify(ComponentEvent.materialised);
        version (http_client)
            enrich_from_nhtsa(vehicle, vin);
    }
    return vehicle;
}


package:

template vehicle_element(string path)
{
    enum ubyte vehicle_element = cast(ubyte)vehicle_elements.find_first(path);
    static assert(vehicle_element < vehicle_elements.length, "no vehicle element '" ~ path ~ "'");
}

Element* find_vehicle_element(Device vehicle, ubyte element)
    => vehicle.find_element(vehicle_elements[element][]);

// the unit the car reports in; an existing element may store another
ScaledUnit vehicle_element_unit(ubyte element)
{
    Format format = vehicle_element_formats[element];
    return format < Format.number ? integer_units[format - Format.integer] : number_units[format - Format.number];
}


private:

enum Format : ubyte
{
    text,
    flag,
    time,
    integer,
    minutes,
    percent,
    volts,
    amps,
    watts,
    kilowatts,
    number,
    celsius,
    kilowatt_hours,
    kilometres_per_hour,
    kilometres,
    degrees,
    metres,
    bar,
}

struct VehicleElement
{
    string path;
    Format format;
}

struct VINInfo
{
    String manufacturer_name;
    String manufacturer_id;
    String model_name;
    String manufacture_location;
    int model_year;
}

__gshared FormatId[Format.max + 1] vehicle_formats;

static immutable ScaledUnit[Format.number - Format.integer] integer_units =
[
    ScaledUnit(), ScaledUnits.minute, ScaledUnits.percent, ScaledUnits.volt, ScaledUnits.ampere, ScaledUnits.watt, ScaledUnits.kilowatt,
];

static immutable ScaledUnit[Format.max + 1 - Format.number] number_units =
[
    ScaledUnit(), ScaledUnits.celsius, ScaledUnits.kilowatt_hour, ScaledUnits.kilometre_per_hour, ScaledUnits.kilometre, ScaledUnits.degree,
    ScaledUnits.metre, ScaledUnits.bar,
];

static immutable vehicle_components = make_table!([
    "info", "DeviceInfo",
    "status", "DeviceStatus",
    "battery", "Battery",
    "charge", "Port",
    "charge.meter", "EnergyMeter",
    "charge.control", "PowerControl",
    "charge.session", "ChargeSession",
    "charging", "VehicleCharging",
    "hvac", "HVAC",
    "access", "VehicleAccess",
    "closures", "VehicleClosures",
    "drive", "VehicleDrive",
    "location", "Location",
    "tyres", "VehicleTyres",
]);

static immutable VehicleElement[] vehicle_element_rows =
[
    VehicleElement("info.name", Format.text),
    VehicleElement("info.type", Format.text),
    VehicleElement("info.serial_number", Format.text),
    VehicleElement("info.manufacturer_name", Format.text),
    VehicleElement("info.manufacturer_id", Format.text),
    VehicleElement("info.model_name", Format.text),
    VehicleElement("info.manufacture_location", Format.text),
    VehicleElement("info.model_year", Format.integer),
    VehicleElement("info.software_version", Format.text),
    VehicleElement("connected", Format.flag),
    VehicleElement("last_seen", Format.time),
    VehicleElement("charging_state", Format.text),
    VehicleElement("minutes_to_full", Format.minutes),
    VehicleElement("charging.enabled", Format.flag),
    VehicleElement("charging.target_soc", Format.percent),
    VehicleElement("charging.scheduled", Format.flag),
    VehicleElement("charging.schedule_time", Format.integer),
    VehicleElement("charging.port_open", Format.flag),
    VehicleElement("battery.soc", Format.percent),
    VehicleElement("battery.usable_soc", Format.percent),
    VehicleElement("battery.full_capacity", Format.kilowatt_hours),
    VehicleElement("battery.capacity_confidence", Format.number),
    VehicleElement("charge.role", Format.text),
    VehicleElement("charge.flow", Format.text),
    VehicleElement("charge.circuit", Format.text),
    VehicleElement("charge.meter.voltage", Format.volts),
    VehicleElement("charge.meter.current", Format.amps),
    VehicleElement("charge.meter.power", Format.watts),
    VehicleElement("charge.session.import", Format.kilowatt_hours),
    VehicleElement("charge.meter.type", Format.text),
    VehicleElement("charge.control.kind", Format.text),
    VehicleElement("charge.control.direction", Format.text),
    VehicleElement("charge.control.unit", Format.text),
    VehicleElement("charge.control.min", Format.amps),
    VehicleElement("charge.control.max", Format.amps),
    VehicleElement("charge.control.step", Format.amps),
    VehicleElement("charge.control.setpoint", Format.amps),
    VehicleElement("hvac.power", Format.flag),
    VehicleElement("hvac.state", Format.text),
    VehicleElement("hvac.mode", Format.text),
    VehicleElement("hvac.temperature", Format.celsius),
    VehicleElement("hvac.outside_temperature", Format.celsius),
    VehicleElement("hvac.target_temperature", Format.celsius),
    VehicleElement("hvac.passenger_target_temperature", Format.celsius),
    VehicleElement("hvac.min_temperature", Format.celsius),
    VehicleElement("hvac.max_temperature", Format.celsius),
    VehicleElement("hvac.fan_speed", Format.integer),
    VehicleElement("hvac.preconditioning", Format.flag),
    VehicleElement("hvac.defrost", Format.text),
    VehicleElement("hvac.climate_keeper_mode", Format.text),
    VehicleElement("hvac.battery.heating", Format.flag),
    VehicleElement("access.locked", Format.flag),
    VehicleElement("access.user_present", Format.flag),
    VehicleElement("closures.driver_front", Format.text),
    VehicleElement("closures.passenger_front", Format.text),
    VehicleElement("closures.driver_rear", Format.text),
    VehicleElement("closures.passenger_rear", Format.text),
    VehicleElement("closures.trunk", Format.text),
    VehicleElement("closures.frunk", Format.text),
    VehicleElement("closures.charge_port", Format.text),
    VehicleElement("drive.gear", Format.text),
    VehicleElement("drive.speed", Format.kilometres_per_hour),
    VehicleElement("drive.power", Format.kilowatts),
    VehicleElement("drive.odometer", Format.kilometres),
    VehicleElement("location.latitude", Format.degrees),
    VehicleElement("location.longitude", Format.degrees),
    VehicleElement("location.heading", Format.degrees),
    VehicleElement("location.accuracy", Format.metres),
    VehicleElement("tyres.front_left.pressure", Format.bar),
    VehicleElement("tyres.front_right.pressure", Format.bar),
    VehicleElement("tyres.rear_left.pressure", Format.bar),
    VehicleElement("tyres.rear_right.pressure", Format.bar),
    VehicleElement("tyres.front_left.warning", Format.flag),
    VehicleElement("tyres.front_right.warning", Format.flag),
    VehicleElement("tyres.rear_left.warning", Format.flag),
    VehicleElement("tyres.rear_right.warning", Format.flag),
    VehicleElement("hvac.steering_wheel.heating_level", Format.integer),
    VehicleElement("hvac.steering_wheel.heater", Format.flag),
    VehicleElement("hvac.seats.front_left.heating_level", Format.integer),
    VehicleElement("hvac.seats.front_right.heating_level", Format.integer),
    VehicleElement("hvac.seats.rear_left.heating_level", Format.integer),
    VehicleElement("hvac.seats.rear_center.heating_level", Format.integer),
    VehicleElement("hvac.seats.rear_right.heating_level", Format.integer),
    VehicleElement("hvac.seats.rear_left_back.heating_level", Format.integer),
    VehicleElement("hvac.seats.rear_right_back.heating_level", Format.integer),
    VehicleElement("hvac.seats.third_row_left.heating_level", Format.integer),
    VehicleElement("hvac.seats.third_row_right.heating_level", Format.integer),
    VehicleElement("hvac.seats.front_left.cooling_level", Format.integer),
    VehicleElement("hvac.seats.front_right.cooling_level", Format.integer),
    VehicleElement("charge.plugged", Format.flag),
    VehicleElement("charge.session.start", Format.time),
];

enum vehicle_element_paths = () {
    string[vehicle_element_rows.length] paths;
    foreach (i, ref row; vehicle_element_rows)
        paths[i] = row.path;
    return paths;
}();

static immutable vehicle_elements = make_table!vehicle_element_paths;

static immutable Format[vehicle_elements.length] vehicle_element_formats = () {
    Format[vehicle_elements.length] formats;
    foreach (i, ref row; vehicle_element_rows)
        formats[i] = row.format;
    return formats;
}();

static immutable text_defaults = make_table!([
    "info.type", "vehicle",
    "charge.role", "connection",
    "charge.flow", "consume",
    "charge.control.kind", "continuous",
    "charge.control.direction", "consume",
    "charge.control.unit", "A",
    "charge.meter.type", "single-phase",
]);

static immutable ubyte['Y' - '1' + 1] vin_year_ordinals =
[
    22, 23, 24, 25, 26, 27, 28, 29, 30,
    0, 0, 0, 0, 0, 0, 0,
    1, 2, 3, 4, 5, 6, 7, 8, 0, 9, 10, 11, 12, 13,
    0, 14, 0, 15, 16, 17, 0, 18, 19, 20, 21,
];

version (http_client)
__gshared const String[12] nhtsa_element_ids = [
    StringLit!"info.manufacturer_name",
    StringLit!"info.brand_name",
    StringLit!"info.model_name",
    StringLit!"info.trim",
    StringLit!"info.series",
    StringLit!"info.body_class",
    StringLit!"info.drive_type",
    StringLit!"info.plant_city",
    StringLit!"info.plant_state",
    StringLit!"info.plant_country",
    StringLit!"info.plant_company",
    StringLit!"info.electrification",
];

static assert(vehicle_components.length % 2 == 0);
static assert(text_defaults.length % 2 == 0);

package bool materialise_vehicle(ref DeviceBuilder b, const(char)[] vin, bool changed)
{
    Device vehicle = b.device;
    foreach (i; 0 .. vehicle_components.length / 2)
        ensure_component(b, vehicle, vehicle_components[i * 2][], vehicle_components[i * 2 + 1][], changed);

    foreach (i; 0 .. vehicle_elements.length)
        define_element(b, vehicle, vehicle_elements[i][], vehicle_formats[vehicle_element_formats[i]], changed);

    foreach (i; 0 .. text_defaults.length / 2)
        changed |= set_default(vehicle, text_defaults[i * 2][], text_defaults[i * 2 + 1]);
    String vehicle_vin = vin.make_string();
    changed |= set_default(vehicle, "info.serial_number", vehicle_vin);
    changed |= set_default(vehicle, "charge.circuit", vehicle_vin);
    changed |= set_default(vehicle, "charge.control.min", 6);
    changed |= set_default(vehicle, "charge.control.step", 1);

    VINInfo vi = decode_vin(vin);
    if (vi.manufacturer_name)
        changed |= set_default(vehicle, "info.manufacturer_name", vi.manufacturer_name);
    if (vi.manufacturer_id)
        changed |= set_default(vehicle, "info.manufacturer_id", vi.manufacturer_id);
    if (vi.model_name)
        changed |= set_default(vehicle, "info.model_name", vi.model_name);
    if (vi.manufacture_location)
        changed |= set_default(vehicle, "info.manufacture_location", vi.manufacture_location);
    if (vi.model_year != 0)
        changed |= set_default(vehicle, "info.model_year", vi.model_year);
    return changed;
}

VINInfo decode_vin(const(char)[] vin)
{
    VINInfo info;
    if (vin.length != 17)
        return info;

    info.manufacturer_id = vin[0 .. 3].make_string();

    const(char)[] wmi = vin[0 .. 3];
    bool is_tesla = false;
    switch (wmi)
    {
        case "5YJ":
            info.manufacturer_name = StringLit!"Tesla";
            info.manufacture_location = StringLit!"Fremont, California, USA";
            is_tesla = true;
            break;
        case "7SA":
            info.manufacturer_name = StringLit!"Tesla";
            info.manufacture_location = StringLit!"USA"; // Exact plant is ambiguous from this WMI.
            is_tesla = true;
            break;
        case "XP7":
            info.manufacturer_name = StringLit!"Tesla";
            info.manufacture_location = StringLit!"Berlin-Brandenburg, Germany";
            is_tesla = true;
            break;
        case "LRW":
            info.manufacturer_name = StringLit!"Tesla";
            info.manufacture_location = StringLit!"Shanghai, China";
            is_tesla = true;
            break;
        default:
            break;
    }

    if (is_tesla)
    {
        switch (vin[3])
        {
            case 'S': info.model_name = StringLit!"Model S"; break;
            case '3': info.model_name = StringLit!"Model 3"; break;
            case 'X': info.model_name = StringLit!"Model X"; break;
            case 'Y': info.model_name = StringLit!"Model Y"; break;
            case 'C': info.model_name = StringLit!"Cybertruck"; break;
            case 'R': info.model_name = StringLit!"Roadster"; break;
            default: break;
        }
    }

    info.model_year = decode_year_code(vin[9]);
    return info;
}

// ISO 3779 repeats year codes every 30 years; assume the 2010-2039 cycle.
int decode_year_code(char c) pure nothrow @nogc @safe
{
    uint i = uint(c - '1');
    if (i >= vin_year_ordinals.length)
        return 0;

    ubyte ordinal = vin_year_ordinals[i];
    return ordinal ? 2009 + ordinal : 0;
}

version (http_client)
{
void enrich_from_nhtsa(Device vehicle, const(char)[] vin)
{
    bool required;
    foreach (ref id; nhtsa_element_ids)
    {
        Element* element = vehicle.find_element(id[]);
        if (!element || element.record_update() == SysTime())
        {
            required = true;
            break;
        }
    }
    if (!required)
        return;

    auto lookup = alloc!NHTSALookup;
    lookup.vin = vin.make_string();
    lookup.send(getTime());
}

const(Variant)* nhtsa_results(ref const HTTPMessage msg, ref Variant root)
{
    if (msg.status_code != 200 || msg.content.length == 0)
        return null;
    root = parse_json(cast(const(char)[])msg.content[]);
    if (!root.isObject)
        return null;
    const(Variant)* results = root.getMember("Results");
    return results && results.isArray ? results : null;
}
}

Component ensure_component(ref DeviceBuilder b, Component parent, const(char)[] id, const(char)[] template_, ref bool changed)
{
    if (Component component = parent.find_component(id))
    {
        if (!component.template_)
        {
            component.template_ = template_.make_string();
            changed = true;
        }
        return component;
    }

    changed = true;
    return b.component(parent, id, template_);
}

Element* define_element(ref DeviceBuilder b, Component vehicle, const(char)[] path, FormatId format, ref bool changed, Access access = Access.read)
{
    Element* element = vehicle.find_element(path);
    if (!element)
    {
        element = b.element(vehicle, path, format);
        element.access = access;
        changed = true;
    }
    else
    {
        Access merged = cast(Access)(element.access | access);
        if (merged != element.access)
        {
            element.access = merged;
            changed = true;
        }
    }
    return element;
}

// seeds a declared element that has never been written
bool set_default(T)(Device vehicle, const(char)[] path, auto ref T value)
{
    Element* element = vehicle.find_element(path);
    assert(element, "vehicle element not declared");
    if (element.record_update() != SysTime())
        return false;
    element.value(value);
    return true;
}


version (http_client)
final class NHTSALookup
{
nothrow @nogc:
    String vin;
    ubyte attempts;

    void send(MonoTime)
    {
        import urt.mem.temp : tconcat;

        const(char)[] url = tconcat("https://vpic.nhtsa.dot.gov/api/vehicles/DecodeVin/", vin, "?format=json");
        if (!http_request(url, &on_response))
            retry();
    }

    int on_response(ref const HTTPMessage msg)
    {
        Variant root;
        const(Variant)* results = nhtsa_results(msg, root);
        if (!results)
        {
            retry();
            return 0;
        }

        scope(exit) free(this);

        Device* v = vin[] in g_app.devices;
        if (v is null)
            return 0;

        DeviceBuilder builder = (*v).edit();
        bool changed;
        foreach (i; 0 .. results.length)
        {
            const(Variant)* entry = &(*results)[i];
            if (!entry.isObject)
                continue;
            const(Variant)* var_node = entry.getMember("Variable");
            const(Variant)* val_node = entry.getMember("Value");
            if (!var_node || !val_node || !var_node.isString || !val_node.isString)
                continue;

            const(char)[] var_name = var_node.asString;
            const(char)[] value    = val_node.asString;
            if (value.length == 0 || value == "Not Applicable" || value == "null")
                continue;

            const(char)[] elem_path;
            switch (var_name)
            {
                case "Manufacturer Name":      elem_path = "info.manufacturer_name"; break;
                case "Make":                   elem_path = "info.brand_name"; break;
                case "Model":                  elem_path = "info.model_name"; break;
                case "Trim":                   elem_path = "info.trim"; break;
                case "Series":                 elem_path = "info.series"; break;
                case "Body Class":             elem_path = "info.body_class"; break;
                case "Drive Type":             elem_path = "info.drive_type"; break;
                case "Plant City":             elem_path = "info.plant_city"; break;
                case "Plant State":            elem_path = "info.plant_state"; break;
                case "Plant Country":          elem_path = "info.plant_country"; break;
                case "Plant Company Name":     elem_path = "info.plant_company"; break;
                case "Electrification Level":  elem_path = "info.electrification"; break;
                default: continue;
            }
            if (Element* e = (*v).find_element(elem_path))
                if (e.record_update() != SysTime())
                    continue;
            builder.constant(elem_path, value.make_string()).access = Access.read;
            changed = true;
        }
        builder.commit();
        if (changed)
            (*v).notify(ComponentEvent.materialised);

        return 0;
    }

private:
    void retry()
    {
        if (!(vin[] in g_app.devices))
        {
            free(this);
            return;
        }
        g_app.schedule(getTime() + dur!"minutes"(1L << attempts), &send);
        if (attempts < 10)
            ++attempts;
    }
}


unittest
{
    assert(decode_year_code('A') == 2010);
    assert(decode_year_code('Y') == 2030);
    assert(decode_year_code('1') == 2031);
    assert(decode_year_code('9') == 2039);
    assert(decode_year_code('0') == 0);
    assert(decode_year_code('I') == 0);
    assert(decode_year_code('Z') == 0);

    auto m3 = decode_vin("5YJ3E1EA5KF000001");
    assert(m3.manufacturer_name[] == "Tesla");
    assert(m3.manufacturer_id[] == "5YJ");
    assert(m3.model_name[] == "Model 3");
    assert(m3.manufacture_location[] == "Fremont, California, USA");
    assert(m3.model_year == 2019);

    assert(decode_vin("5YJSA1H22EFP00000").model_name[] == "Model S");
    assert(decode_vin("5YJSA1H22EFP00000").model_year == 2014);
    assert(decode_vin("5YJXCAE45GF000001").model_name[] == "Model X");
    assert(decode_vin("5YJYGDEE5LF000001").model_name[] == "Model Y");
    assert(decode_vin("5YJYGDEE5LF000001").model_year == 2020);

    auto berlin = decode_vin("XP7YGCEE5PB000001");
    assert(berlin.manufacturer_name[] == "Tesla");
    assert(berlin.manufacture_location[] == "Berlin-Brandenburg, Germany");
    assert(berlin.model_year == 2023);

    auto shanghai = decode_vin("LRW3E7FA5LC000001");
    assert(shanghai.manufacturer_name[] == "Tesla");
    assert(shanghai.manufacture_location[] == "Shanghai, China");

    auto unknown = decode_vin("7G2CEHED5RA000001");
    assert(unknown.manufacturer_name == String());
    assert(unknown.manufacturer_id[] == "7G2");
    assert(unknown.model_year == 2024);

    assert(decode_vin("").manufacturer_id == String());
    assert(decode_vin("TOO_SHORT").manufacturer_id == String());

    version (http_client)
    {
        bool answered(ushort status, const(char)[] body, size_t count = 0)
        {
            HTTPMessage msg;
            msg.status_code = status;
            msg.content = cast(ubyte[])body;
            Variant root;
            const(Variant)* results = nhtsa_results(msg, root);
            return results && results.length == count;
        }
        assert(answered(200, `{"Count":0,"Results":[]}`));
        assert(answered(200, `{"Results":[{"Variable":"Make","Value":"TESLA"}]}`, 1));
        assert(!answered(200, `{"Results":[`));
        assert(!answered(200, `not json`));
        assert(!answered(200, `{"Message":"busy"}`));
        assert(!answered(200, `{"Results":{}}`));
        assert(!answered(200, ``));
        assert(!answered(503, `{"Results":[]}`));
    }
}
