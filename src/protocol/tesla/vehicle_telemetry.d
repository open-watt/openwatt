module protocol.tesla.vehicle_telemetry;

import urt.si;
import urt.string;
import urt.time : SysTime;

import manager.device;
import manager.element;
import manager.features : has;

import protocol.tesla.vehicle_device;

import tools.protobuf;

static assert(has!"tesla_vehicle", "Tesla vehicle BLE requires an AES-GCM/ECDH P-256 crypto backend");

nothrow @nogc:


// numbered as the fields of the car's VehicleData message
enum TelemetryGroup : ubyte
{
    climate = 4,
    drive = 5,
    location = 8,
    closures = 9,
    tyres = 19,
}

static immutable TelemetryGroup[5] telemetry_groups = [TelemetryGroup.climate, TelemetryGroup.drive, TelemetryGroup.location, TelemetryGroup.closures, TelemetryGroup.tyres];

struct Telemetry
{
nothrow @nogc:

    this(TelemetryGroup group)
    {
        _rows = rows_of(group);
    }

    // a repeated message adds to what came before
    bool decode(const(ubyte)[] message)
    {
        ProtoReader reader = ProtoReader(message);
        while (reader.next())
        {
            foreach (i, ref row; _rows)
            {
                if (row.field != reader.id || wire_of(row.kind) != reader.wire)
                    continue;
                if (reader.wire == WireType.length_delimited)
                {
                    ProtoReader choice = ProtoReader(reader.bytes);
                    _values[i] = choice.next() ? choice.id : 0;
                    while (choice.next()) {}
                    if (choice.failed)
                        return false;
                }
                else
                    _values[i] = cast(uint)reader.value;
                _present |= 1u << i;
            }
        }
        return !reader.failed;
    }

    void publish(Device vehicle, SysTime now, Subscriber controls)
    {
        foreach (i, ref row; _rows)
        {
            if (!(_present & (1u << i)))
                continue;
            uint raw = _values[i];
            if (row.pair != Pair.alone && (_present & (2u << i)))
            {
                if (row.pair == Pair.either)
                    _values[i + 1] |= raw;
                continue;
            }

            Element* element = vehicle.find_vehicle_element(row.element);
            if (!element)
                continue;
            bool control = row.element == vehicle_element!"hvac.power" || row.element == vehicle_element!"hvac.target_temperature";
            Subscriber who = control ? controls : null;
            ScaledUnit unit = row.kind > Kind.flag && row.kind < Kind.open ? vehicle_element_unit(row.element) : ScaledUnit();
            switch (row.kind)
            {
                case Kind.flag:
                    element.value(raw != 0, now, who);
                    break;
                case Kind.integer:
                    element.value(Quantity!int(cast(int)raw, unit), now, who);
                    break;
                case Kind.number:
                    write_number(element, unit, *cast(const(float)*)&raw, now, who);
                    break;
                case Kind.mph:
                    write_number(element, unit, raw * kilometres_per_mile, now);
                    break;
                case Kind.mph_number:
                    write_number(element, unit, *cast(const(float)*)&raw * kilometres_per_mile, now);
                    break;
                case Kind.hundredths_mile:
                    write_number(element, unit, cast(int)raw * (kilometres_per_mile / 100), now);
                    break;
                default:
                    uint first = choice_starts[row.kind - Kind.open];
                    uint count = choice_starts[row.kind + 1 - Kind.open] - first;
                    if (row.kind <= Kind.auto_off)
                        raw = raw != 0;
                    element.value(choice_names[first + (raw < count ? raw : 0)], now);
                    break;
            }
        }
    }

private:
    const(Row)[] _rows;
    uint _present;
    uint[32] _values;
}


private:

enum float kilometres_per_mile = 1.609344f;

enum Kind : ubyte
{
    flag,
    integer,
    mph,
    hundredths_mile,
    number,
    mph_number,
    open,
    on_off,
    auto_off,
    gear,
    defrost,
    keeper,
}

// how a row combines with the next one when the car reports both
enum Pair : ubyte
{
    alone,
    fallback,
    either,
}

struct Row
{
    ubyte field;
    Kind kind;
    ubyte element;
    Pair pair;
}

static immutable Row[27] climate_rows =
[
    Row(30, Kind.keeper, vehicle_element!"hvac.climate_keeper_mode"),
    Row(35, Kind.defrost, vehicle_element!"hvac.defrost"),
    Row(101, Kind.number, vehicle_element!"hvac.temperature"),
    Row(102, Kind.number, vehicle_element!"hvac.outside_temperature"),
    Row(103, Kind.number, vehicle_element!"hvac.target_temperature"),
    Row(104, Kind.number, vehicle_element!"hvac.passenger_target_temperature"),
    Row(109, Kind.integer, vehicle_element!"hvac.fan_speed"),
    Row(110, Kind.flag, vehicle_element!"hvac.power"),
    Row(110, Kind.on_off, vehicle_element!"hvac.state"),
    Row(110, Kind.auto_off, vehicle_element!"hvac.mode"),
    Row(111, Kind.number, vehicle_element!"hvac.min_temperature"),
    Row(112, Kind.number, vehicle_element!"hvac.max_temperature"),
    Row(113, Kind.integer, vehicle_element!"hvac.seats.front_left.heating_level"),
    Row(114, Kind.integer, vehicle_element!"hvac.seats.front_right.heating_level"),
    Row(115, Kind.integer, vehicle_element!"hvac.seats.rear_left.heating_level"),
    Row(116, Kind.integer, vehicle_element!"hvac.seats.rear_right.heating_level"),
    Row(117, Kind.integer, vehicle_element!"hvac.seats.rear_center.heating_level"),
    Row(118, Kind.integer, vehicle_element!"hvac.seats.rear_right_back.heating_level"),
    Row(119, Kind.integer, vehicle_element!"hvac.seats.rear_left_back.heating_level"),
    Row(120, Kind.integer, vehicle_element!"hvac.seats.third_row_right.heating_level"),
    Row(121, Kind.integer, vehicle_element!"hvac.seats.third_row_left.heating_level"),
    Row(122, Kind.flag, vehicle_element!"hvac.battery.heating"),
    Row(128, Kind.flag, vehicle_element!"hvac.preconditioning"),
    Row(139, Kind.integer, vehicle_element!"hvac.seats.front_left.cooling_level"),
    Row(140, Kind.integer, vehicle_element!"hvac.seats.front_right.cooling_level"),
    Row(125, Kind.flag, vehicle_element!"hvac.steering_wheel.heater", Pair.fallback),
    Row(148, Kind.integer, vehicle_element!"hvac.steering_wheel.heating_level"),
];

static immutable Row[5] drive_rows =
[
    Row(1, Kind.gear, vehicle_element!"drive.gear"),
    Row(102, Kind.mph, vehicle_element!"drive.speed", Pair.fallback),
    Row(106, Kind.mph_number, vehicle_element!"drive.speed"),
    Row(103, Kind.integer, vehicle_element!"drive.power"),
    Row(105, Kind.hundredths_mile, vehicle_element!"drive.odometer"),
];

static immutable Row[4] location_rows =
[
    Row(101, Kind.number, vehicle_element!"location.latitude"),
    Row(102, Kind.number, vehicle_element!"location.longitude"),
    Row(103, Kind.integer, vehicle_element!"location.heading"),
    Row(118, Kind.number, vehicle_element!"location.accuracy"),
];

static immutable Row[8] closures_rows =
[
    Row(101, Kind.open, vehicle_element!"closures.driver_front"),
    Row(102, Kind.open, vehicle_element!"closures.driver_rear"),
    Row(103, Kind.open, vehicle_element!"closures.passenger_front"),
    Row(104, Kind.open, vehicle_element!"closures.passenger_rear"),
    Row(105, Kind.open, vehicle_element!"closures.frunk"),
    Row(106, Kind.open, vehicle_element!"closures.trunk"),
    Row(113, Kind.flag, vehicle_element!"access.locked"),
    Row(114, Kind.flag, vehicle_element!"access.user_present"),
];

static immutable Row[12] tyre_rows =
[
    Row(2, Kind.number, vehicle_element!"tyres.front_left.pressure"),
    Row(3, Kind.number, vehicle_element!"tyres.front_right.pressure"),
    Row(4, Kind.number, vehicle_element!"tyres.rear_left.pressure"),
    Row(5, Kind.number, vehicle_element!"tyres.rear_right.pressure"),
    Row(10, Kind.flag, vehicle_element!"tyres.front_left.warning", Pair.either),
    Row(14, Kind.flag, vehicle_element!"tyres.front_left.warning"),
    Row(11, Kind.flag, vehicle_element!"tyres.front_right.warning", Pair.either),
    Row(15, Kind.flag, vehicle_element!"tyres.front_right.warning"),
    Row(12, Kind.flag, vehicle_element!"tyres.rear_left.warning", Pair.either),
    Row(16, Kind.flag, vehicle_element!"tyres.rear_left.warning"),
    Row(13, Kind.flag, vehicle_element!"tyres.rear_right.warning", Pair.either),
    Row(17, Kind.flag, vehicle_element!"tyres.rear_right.warning"),
];

static assert(climate_rows.length <= 32);

static immutable choice_names = make_table!([
    "closed", "open",
    "off", "on",
    "off", "auto",
    "unknown", "invalid", "park", "reverse", "neutral", "drive", "unavailable",
    "unknown", "off", "normal", "max",
    "unknown", "unknown", "off", "on", "dog", "party",
]);

static immutable ubyte[Kind.max + 2 - Kind.open] choice_starts = [0, 2, 4, 6, 13, 17, choice_names.length];

const(Row)[] rows_of(TelemetryGroup group)
{
    final switch (group)
    {
        case TelemetryGroup.climate:  return climate_rows;
        case TelemetryGroup.drive:    return drive_rows;
        case TelemetryGroup.location: return location_rows;
        case TelemetryGroup.closures: return closures_rows;
        case TelemetryGroup.tyres:    return tyre_rows;
    }
}

WireType wire_of(Kind kind) pure
{
    if (kind >= Kind.gear)
        return WireType.length_delimited;
    return kind == Kind.number || kind == Kind.mph_number ? WireType.fixed32 : WireType.varint;
}

void write_number(Element* element, ScaledUnit unit, float value, SysTime now, Subscriber who = null)
{
    element.value(Quantity!float(value, unit), now, who);
}
