module manager.profile.known_elements;

version (profile):

import urt.string;

import manager.element;
import manager.profile : Frequency;

nothrow @nogc:


// give an element the name, description and display unit its component template defines, where it has none
void fill_known_element(Element* e, const(char)[] template_)
{
    if (!e.name.empty && !e.desc.empty && !e.display_unit.empty)
        return;

    char[packed_elements.longest] buffer = void;
    const(ubyte)* p = packed_table.ptr;
    while (*p)
    {
        bool wanted = unpack(p, buffer) == template_;
        while (*p)
        {
            if (!wanted || unpack(p, buffer) != e.id[])
            {
                // a rejected id was consumed by unpack
                foreach (i; 0 .. wanted ? 3 : 4)
                    while (*p++) {}
                continue;
            }

            const(char)[] units = unpack(p, buffer);
            if (e.display_unit.empty && units.length)
                e.display_unit = units.make_string();
            const(char)[] name = unpack(p, buffer);
            if (!name.length)
                name = name_from_id(e.id[], buffer);
            if (e.name.empty)
                e.name = name.make_string();
            const(char)[] desc = unpack(p, buffer);
            if (e.desc.empty && desc.length)
                e.desc = desc.make_string();
            return;
        }
        if (wanted)
            return;
        ++p;
    }
}


private:

// The table is packed at compile time. Each template is its name, its elements, then a zero; the last template is
// followed by another zero. An element is its id, units, name and desc, each ending with a zero, and the name is
// left empty when it is the id in title case. A byte with the high bit set stands for one of the words.

struct KnownElement
{
    string id, units, name, desc;
    Frequency update_frequency;
}

struct KnownElements
{
    string name;
    KnownElement[] elements;
}

struct Packed(size_t capacity)
{
    ubyte[capacity] data;
    size_t length, longest;
}

enum packed_elements = pack_elements(g_well_known_elements);
enum packed_words = pack_words(g_words);
immutable ubyte[packed_elements.length] packed_table = packed_elements.data[0 .. packed_elements.length];
immutable ubyte[packed_words.length] word_table = packed_words.data[0 .. packed_words.length];

const(char)[] unpack(ref const(ubyte)* p, ref char[packed_elements.longest] buffer)
{
    size_t length;
    while (ubyte c = *p++)
    {
        if (c < 0x80)
        {
            buffer.ptr[length++] = c;
            continue;
        }
        const(ubyte)* word = word_table.ptr;
        foreach (i; 0x80 .. c)
            word += 1 + *word;
        foreach (i; 1 .. 1 + *word)
            buffer.ptr[length++] = word[i];
    }
    return buffer.ptr[0 .. length];
}

const(char)[] name_from_id(const(char)[] id, ref char[packed_elements.longest] buffer)
{
    bool start = true;
    foreach (i, c; id)
    {
        buffer.ptr[i] = c == '_' ? ' ' : start && c >= 'a' && c <= 'z' ? cast(char)(c - 0x20) : c;
        start = c == '_';
    }
    return buffer.ptr[0 .. id.length];
}

bool is_name_from_id(string id, string name)
{
    if (id.length != name.length)
        return false;
    foreach (i, c; id)
    {
        bool start = i == 0 || id[i - 1] == '_';
        char expect = c == '_' ? ' ' : start && c >= 'a' && c <= 'z' ? cast(char)(c - 0x20) : c;
        if (name[i] != expect)
            return false;
    }
    return true;
}

auto pack_words(const string[] words)
{
    assert(words.length <= 0x80, "a word must fit in seven bits");
    Packed!1024 r;
    foreach (word; words)
    {
        r.data[r.length++] = cast(ubyte)word.length;
        foreach (c; word)
            r.data[r.length++] = c;
    }
    return r;
}

auto pack_elements(const KnownElements[] templates)
{
    Packed!16384 r;

    // words by first character, so that only plausible ones are compared
    ubyte[0x80][256] starting;
    ubyte[256] num_starting;
    foreach (i, word; g_words)
        starting[word[0]][num_starting[word[0]]++] = cast(ubyte)i;

    void pack(string text)
    {
        if (text.length > r.longest)
            r.longest = text.length;

        // the shortest encoding of every tail, built from the end
        ushort[256] cost;
        ubyte[256] pick;
        foreach_reverse (i; 0 .. text.length)
        {
            cost[i] = cast(ushort)(text[i] < 0x80 ? cost[i + 1] + 1 : 0x1000);
            foreach (w; starting[text[i]][0 .. num_starting[text[i]]])
            {
                string word = g_words[w];
                if (word.length <= text.length - i && text[i .. i + word.length] == word && cost[i + word.length] + 1 < cost[i])
                {
                    cost[i] = cast(ushort)(cost[i + word.length] + 1);
                    pick[i] = cast(ubyte)(0x80 | w);
                }
            }
        }
        assert(cost[0] < 0x1000, "text outside ASCII needs a word");

        for (size_t i = 0; i < text.length; i += pick[i] ? g_words[pick[i] & 0x7F].length : 1)
            r.data[r.length++] = pick[i] ? pick[i] : text[i];
        r.data[r.length++] = 0;
    }

    foreach (ref t; templates)
    {
        pack(t.name);
        foreach (ref e; t.elements)
        {
            assert(e.id.length && e.name.length, "a known element needs an id and a name");
            pack(e.id);
            pack(e.units);
            pack(is_name_from_id(e.id, e.name) ? null : e.name);
            pack(e.desc);
            if (e.name.length > r.longest)
                r.longest = e.name.length;
        }
        r.data[r.length++] = 0;
    }
    r.data[r.length++] = 0;
    return r;
}

// the common fragments of the text below, most used first because the decoder counts its way to them
immutable string[] g_words = [
    "in", "er", "nergy", "ctive ", "port", "te", "ower", "e ", "Phase ", "an", " a", "et", "al", "reactive", "on",
    "or", "im", "pparent", "ea", "en", "emand", "ed", "t ", "oltage", "at", "ar", " c", "el", "it", " (", " e",
    "urrent", "tion", "s ", "ac", "ex", "lo", "ec", " d", "emperature", "ic", "Maximum ", "charg", "th",
    " accumulated ", "es", " A", "kvarh", " t", " s", "ur", "d ", "Total ", " of ", " E", "un", "ddress", "apacit",
    "bsolu", "od", "y ", "| ", "dis", " 3", " 2", " 1", "imum ", "ra", " S", "st", "mp", "re", "abl", "_c", " T",
    "max_", "la", " P", "po", "iv", "wa", "ch", " C", "°C", "ma", "ou", "kWh", "name", "si", "C ", "_d", "id", "Ex",
    "ype", "om", "ductive", "In", "_p", "Im", "us", "tatus", "Bool", "kVAh", "eff", "du", "k ", "ge", "to", "whil",
    "um", "ip", "_a", "B ", "A ", "off", "ig", "Numb", "ol", "ircu", "Gros", "ycl", ") R", "Dev", "tpu", "Defaul",
    "e-to-l", "passw", "Quadr",
];

enum KnownElements[] g_well_known_elements = [
    KnownElements("DeviceInfo", g_DeviceInfo_elements),
    KnownElements("DeviceStatus", g_DeviceStatus_elements),
    KnownElements("Network", g_Network_elements),
    KnownElements("Modbus", g_Modbus_elements),
    KnownElements("Ethernet", g_Ethernet_elements),
    KnownElements("Wifi", g_Wifi_elements),
    KnownElements("Cellular", g_Cellular_elements),
    KnownElements("Zigbee", g_Zigbee_elements),
    KnownElements("EnergyMeter", g_EnergyMeter_elements),
    KnownElements("Battery", g_Battery_elements),
    KnownElements("BatteryConfig", g_BatteryConfig_elements),
    KnownElements("Solar", g_Solar_elements),
    KnownElements("SolarConfig", g_SolarConfig_elements),
    KnownElements("Inverter", g_Inverter_elements),
    KnownElements("InverterConfig", g_InverterConfig_elements),
    KnownElements("EVSE", g_EVSE_elements),
    KnownElements("Port", g_Port_elements),
    KnownElements("Vehicle", g_Vehicle_elements),
    KnownElements("WaterHeater", g_WaterHeater_elements),
    KnownElements("PowerControl", g_PowerControl_elements),
    KnownElements("Switch", g_Switch_elements),
    KnownElements("Light", g_Light_elements),
    KnownElements("Button", g_Button_elements),
    KnownElements("ContactSensor", g_ContactSensor_elements),
    KnownElements("ModbusConfig", g_ModbusConfig_elements),
    KnownElements("EthernetConfig", g_EthernetConfig_elements),
    KnownElements("WifiConfig", g_WifiConfig_elements),
    KnownElements("CellularConfig", g_CellularConfig_elements),
    KnownElements("ZigbeeConfig", g_ZigbeeConfig_elements),
];

enum KnownElement[] g_DeviceInfo_elements = [
    KnownElement("type", null, "Device Type", "Device category", Frequency.constant),
    KnownElement("name", null, "Device Name", "Device display name", Frequency.constant),
    KnownElement("manufacturer_name", null, "Manufacturer", "Manufacturer display name", Frequency.constant),
    KnownElement("manufacturer_id", null, "Manufacturer ID", "Manufacturer identifier code", Frequency.constant),
    KnownElement("brand_name", null, "Brand", "Brand display name", Frequency.constant),
    KnownElement("brand_id", null, "Brand ID", "Brand identifier code", Frequency.constant),
    KnownElement("model_name", null, "Model", "Model display name", Frequency.constant),
    KnownElement("model_id", null, "Model ID", "Model identifier code", Frequency.constant),
    KnownElement("serial_number", null, "Serial Number", null, Frequency.constant),
    KnownElement("firmware_version", null, "Firmware Version", null, Frequency.constant),
    KnownElement("hardware_version", null, "Hardware Version", null, Frequency.constant),
    KnownElement("software_version", null, "Software Version", null, Frequency.constant),
    KnownElement("app_ver", null, "Application Version", "Zigbee application version", Frequency.constant),
    KnownElement("zcl_ver", null, "ZCL Version", "Zigbee ZCL version", Frequency.constant),
];

enum KnownElement[] g_DeviceStatus_elements = [
    KnownElement("time", "systime", "Current Time", null, Frequency.high),
    KnownElement("up_time", "s", "Uptime", null, Frequency.high),
    KnownElement("running_time", "s", "Running Time", "Total Running Time", Frequency.high),
    KnownElement("running_time_with_load", "s", "Running Time With Load", "Running time under load", Frequency.high),
];

enum KnownElement[] g_Network_elements = [
    KnownElement("mode", null, "Network Mode", "Active network mode/type", Frequency.high),
];

enum KnownElement[] g_Modbus_elements = [
    KnownElement("status", null, "Connection Status", null, Frequency.high),
    KnownElement("variant", null, "Protocol Variant", "rtu, tcp, or ascii", Frequency.constant),
    KnownElement("address", null, "Device Address", "Modbus slave/unit address", Frequency.constant),
];

enum KnownElement[] g_Ethernet_elements = [
    KnownElement("status", null, "Connection Status", null, Frequency.high),
    KnownElement("link_speed", "Mbps", "Link Speed", null, Frequency.high),
    KnownElement("mac_address", null, "MAC Address", null, Frequency.low),
    KnownElement("ip_address", null, "IP Address", null, Frequency.medium),
    KnownElement("gateway", null, "Default Gateway", null, Frequency.medium),
];

enum KnownElement[] g_Wifi_elements = [
    KnownElement("status", null, "Connection Status", null, Frequency.high),
    KnownElement("ssid", null, "SSID", "Connected network SSID", Frequency.high),
    KnownElement("rssi", "dBm", "Signal Strength", null, Frequency.high),
    KnownElement("bssid", null, "BSSID", "Connected AP MAC address", Frequency.high),
    KnownElement("channel", null, "Channel", "Wi-Fi channel", Frequency.high),
];

enum KnownElement[] g_Cellular_elements = [
    KnownElement("status", null, "Connection Status", null, Frequency.high),
    KnownElement("signal_strength", "dBm", "Signal Strength", null, Frequency.realtime),
    KnownElement("operator", null, "Network Operator", null, Frequency.low),
    KnownElement("imei", null, "Device IMEI", null, Frequency.low),
    KnownElement("iccid", null, "SIM ICCID", "ID of GPRS/4G module", Frequency.low),
    KnownElement("ip_address", null, "IP Address", null, Frequency.medium),
];

enum KnownElement[] g_Zigbee_elements = [
    KnownElement("status", null, "Connection Status", null, Frequency.high),
    KnownElement("rssi", "dBm", "Received Signal Power", null, Frequency.realtime),
    KnownElement("lqi", null, "Link Quality Index", null, Frequency.realtime),
    KnownElement("eui", null, "EUI64", "MAC address", Frequency.low),
    KnownElement("address", null, "Network Address", null, Frequency.medium),
];

enum KnownElement[] g_EnergyMeter_elements = [
    KnownElement("type", "CircuitType", "Meter Type", "Circuit type of energy meter", Frequency.constant),
    KnownElement("voltage", "V", "Voltage", "Line voltage", Frequency.realtime),
    KnownElement("voltage1", "V", "Voltage 1", "Phase A Voltage", Frequency.realtime),
    KnownElement("voltage2", "V", "Voltage 2", "Phase B Voltage", Frequency.realtime),
    KnownElement("voltage3", "V", "Voltage 3", "Phase C Voltage", Frequency.realtime),
    KnownElement("ipv", "V", "Inter-Phase Voltage", "Line-to-line voltage average", Frequency.realtime),
    KnownElement("ipv1", "V", "Inter-Phase Voltage 1", "Line-to-line voltage AB", Frequency.realtime),
    KnownElement("ipv2", "V", "Inter-Phase Voltage 2", "Line-to-line voltage BC", Frequency.realtime),
    KnownElement("ipv3", "V", "Inter-Phase Voltage 3", "Line-to-line voltage CA", Frequency.realtime),
    KnownElement("current", "A", "Current", "Line current", Frequency.realtime),
    KnownElement("current1", "A", "Current 1", "Phase A Current", Frequency.realtime),
    KnownElement("current2", "A", "Current 2", "Phase B Current", Frequency.realtime),
    KnownElement("current3", "A", "Current 3", "Phase C Current", Frequency.realtime),
    KnownElement("power", "W", "Active Power", null, Frequency.realtime),
    KnownElement("power1", "W", "Active Power 1", "Phase A Active Power", Frequency.realtime),
    KnownElement("power2", "W", "Active Power 2", "Phase B Active Power", Frequency.realtime),
    KnownElement("power3", "W", "Active Power 3", "Phase C Active Power", Frequency.realtime),
    KnownElement("apparent", "VA", "Apparent Power", null, Frequency.realtime),
    KnownElement("apparent1", "VA", "Apparent Power 1", "Phase A Apparent Power", Frequency.realtime),
    KnownElement("apparent2", "VA", "Apparent Power 2", "Phase B Apparent Power", Frequency.realtime),
    KnownElement("apparent3", "VA", "Apparent Power 3", "Phase C Apparent Power", Frequency.realtime),
    KnownElement("reactive", "var", "Reactive Power", null, Frequency.realtime),
    KnownElement("reactive1", "var", "Reactive Power 1", "Phase A Reactive Power", Frequency.realtime),
    KnownElement("reactive2", "var", "Reactive Power 2", "Phase B Reactive Power", Frequency.realtime),
    KnownElement("reactive3", "var", "Reactive Power 3", "Phase C Reactive Power", Frequency.realtime),
    KnownElement("pf", "1", "Power Factor", null, Frequency.realtime),
    KnownElement("pf1", "1", "Power Factor 1", "Phase A Power Factor", Frequency.realtime),
    KnownElement("pf2", "1", "Power Factor 2", "Phase B Power Factor", Frequency.realtime),
    KnownElement("pf3", "1", "Power Factor 3", "Phase C Power Factor", Frequency.realtime),
    KnownElement("frequency", "Hz", "Frequency", "Line frequency", Frequency.realtime),
    KnownElement("phase", "deg", "Phase Angle", null, Frequency.realtime),
//    KnownElement("nature", "LoadNature", "Load Nature", "Load nature", Frequency.constant), // TODO: maybe move the LoadNature enum into core and make it 1st class?

    // cumulative energy
    KnownElement("type", "CircuitType", "Meter Type", "Circuit type of energy meter", Frequency.constant),
    KnownElement("import", "kWh", "Total Import Energy", "Accumulated imported active energy", Frequency.medium),
    KnownElement("import1", "kWh", "Total Import Energy 1", "Phase A imported active energy", Frequency.medium),
    KnownElement("import2", "kWh", "Total Import Energy 2", "Phase B imported active energy", Frequency.medium),
    KnownElement("import3", "kWh", "Total Import Energy 3", "Phase C imported active energy", Frequency.medium),
    KnownElement("export", "kWh", "Total Export Energy", "Accumulated exported active energy", Frequency.medium),
    KnownElement("export1", "kWh", "Total Export Energy 1", "Phase A exported active energy", Frequency.medium),
    KnownElement("export2", "kWh", "Total Export Energy 2", "Phase B exported active energy", Frequency.medium),
    KnownElement("export3", "kWh", "Total Export Energy 3", "Phase C exported active energy", Frequency.medium),
    KnownElement("net", "kWh", "Total (Net) Active Energy", "Net accumulated active energy", Frequency.medium),
    KnownElement("net1", "kWh", "Total (Net) Active Energy 1", "Phase A net accumulated active energy", Frequency.medium),
    KnownElement("net2", "kWh", "Total (Net) Active Energy 2", "Phase B net accumulated active energy", Frequency.medium),
    KnownElement("net3", "kWh", "Total (Net) Active Energy 3", "Phase C net accumulated active energy", Frequency.medium),
    KnownElement("absolute", "kWh", "Gross (Absolute) Active Energy", "Absolute accumulated active energy", Frequency.medium),
    KnownElement("absolute1", "kWh", "Gross (Absolute) Active Energy 1", "Phase A absolute accumulated active energy", Frequency.medium),
    KnownElement("absolute2", "kWh", "Gross (Absolute) Active Energy 2", "Phase B absolute accumulated active energy", Frequency.medium),
    KnownElement("absolute3", "kWh", "Gross (Absolute) Active Energy 3", "Phase C absolute accumulated active energy", Frequency.medium),
    KnownElement("q1", "kvarh", "Reactive Energy Q1", "Quadrant 1 reactive energy (active import, inductive)", Frequency.medium),
    KnownElement("q2", "kvarh", "Reactive Energy Q2", "Quadrant 2 reactive energy (active export, inductive)", Frequency.medium),
    KnownElement("q3", "kvarh", "Reactive Energy Q3", "Quadrant 3 reactive energy (active export, capacitive)", Frequency.medium),
    KnownElement("q4", "kvarh", "Reactive Energy Q4", "Quadrant 4 reactive energy (active import, capacitive)", Frequency.medium),
    KnownElement("inductive", "kvarh", "Inductive Reactive Energy", "Total inductive reactive energy (= q1 + q2)", Frequency.medium),
    KnownElement("inductive1", "kvarh", "Inductive Reactive Energy 1", "Phase A inductive reactive energy", Frequency.medium),
    KnownElement("inductive2", "kvarh", "Inductive Reactive Energy 2", "Phase B inductive reactive energy", Frequency.medium),
    KnownElement("inductive3", "kvarh", "Inductive Reactive Energy 3", "Phase C inductive reactive energy", Frequency.medium),
    KnownElement("capacitive", "kvarh", "Capacitive Reactive Energy", "Total capacitive reactive energy (= q3 + q4)", Frequency.medium),
    KnownElement("capacitive1", "kvarh", "Capacitive Reactive Energy 1", "Phase A capacitive reactive energy", Frequency.medium),
    KnownElement("capacitive2", "kvarh", "Capacitive Reactive Energy 2", "Phase B capacitive reactive energy", Frequency.medium),
    KnownElement("capacitive3", "kvarh", "Capacitive Reactive Energy 3", "Phase C capacitive reactive energy", Frequency.medium),
    KnownElement("net_reactive", "kvarh", "Total (Net) Reactive Energy", "Net accumulated reactive energy", Frequency.medium),
    KnownElement("net_reactive1", "kvarh", "Total (Net) Reactive Energy 1", "Phase A net accumulated reactive energy", Frequency.medium),
    KnownElement("net_reactive2", "kvarh", "Total (Net) Reactive Energy 2", "Phase B net accumulated reactive energy", Frequency.medium),
    KnownElement("net_reactive3", "kvarh", "Total (Net) Reactive Energy 3", "Phase C net accumulated reactive energy", Frequency.medium),
    KnownElement("absolute_reactive", "kvarh", "Gross (Absolute) Reactive Energy", "Absolute accumulated reactive energy", Frequency.medium),
    KnownElement("absolute_reactive1", "kvarh", "Gross (Absolute) Reactive Energy 1", "Phase A absolute accumulated reactive energy", Frequency.medium),
    KnownElement("absolute_reactive2", "kvarh", "Gross (Absolute) Reactive Energy 2", "Phase B absolute accumulated reactive energy", Frequency.medium),
    KnownElement("absolute_reactive3", "kvarh", "Gross (Absolute) Reactive Energy 3", "Phase C absolute accumulated reactive energy", Frequency.medium),
    // reactive energy split by ACTIVE power direction (orthogonal to inductive/capacitive Q-sign split)
    KnownElement("reactive_import", "kvarh", "Reactive Energy (Active Import)", "Reactive energy accumulated while active power was imported (= q1 + q4)", Frequency.medium),
    KnownElement("reactive_import1", "kvarh", "Reactive Energy (Active Import) 1", "Phase A reactive energy accumulated while active was imported", Frequency.medium),
    KnownElement("reactive_import2", "kvarh", "Reactive Energy (Active Import) 2", "Phase B reactive energy accumulated while active was imported", Frequency.medium),
    KnownElement("reactive_import3", "kvarh", "Reactive Energy (Active Import) 3", "Phase C reactive energy accumulated while active was imported", Frequency.medium),
    KnownElement("reactive_export", "kvarh", "Reactive Energy (Active Export)", "Reactive energy accumulated while active power was exported (= q2 + q3)", Frequency.medium),
    KnownElement("reactive_export1", "kvarh", "Reactive Energy (Active Export) 1", "Phase A reactive energy accumulated while active was exported", Frequency.medium),
    KnownElement("reactive_export2", "kvarh", "Reactive Energy (Active Export) 2", "Phase B reactive energy accumulated while active was exported", Frequency.medium),
    KnownElement("reactive_export3", "kvarh", "Reactive Energy (Active Export) 3", "Phase C reactive energy accumulated while active was exported", Frequency.medium),

    // apparent energy split by active flow direction at sample time
    KnownElement("apparent_import", "kVAh", "Apparent Import Energy", "Apparent energy accumulated while active power flowing in", Frequency.medium),
    KnownElement("apparent_import1", "kVAh", "Apparent Import Energy 1", "Phase A apparent import energy", Frequency.medium),
    KnownElement("apparent_import2", "kVAh", "Apparent Import Energy 2", "Phase B apparent import energy", Frequency.medium),
    KnownElement("apparent_import3", "kVAh", "Apparent Import Energy 3", "Phase C apparent import energy", Frequency.medium),
    KnownElement("apparent_export", "kVAh", "Apparent Export Energy", "Apparent energy accumulated while active power flowing out", Frequency.medium),
    KnownElement("apparent_export1", "kVAh", "Apparent Export Energy 1", "Phase A apparent export energy", Frequency.medium),
    KnownElement("apparent_export2", "kVAh", "Apparent Export Energy 2", "Phase B apparent export energy", Frequency.medium),
    KnownElement("apparent_export3", "kVAh", "Apparent Export Energy 3", "Phase C apparent export energy", Frequency.medium),

    KnownElement("total_apparent", "kVAh", "Total Apparent Energy", "Accumulated apparent energy", Frequency.medium),
    KnownElement("total_apparent1", "kVAh", "Total Apparent Energy 1", "Phase A accumulated apparent energy", Frequency.medium),
    KnownElement("total_apparent2", "kVAh", "Total Apparent Energy 2", "Phase B accumulated apparent energy", Frequency.medium),
    KnownElement("total_apparent3", "kVAh", "Total Apparent Energy 3", "Phase C accumulated apparent energy", Frequency.medium),

    // demand
    KnownElement("demand", "W", "Active Demand", "Active power demand", Frequency.medium),
    KnownElement("demand1", "W", "Active Demand 1", "Phase A active power demand", Frequency.medium),
    KnownElement("demand2", "W", "Active Demand 2", "Phase B active power demand", Frequency.medium),
    KnownElement("demand3", "W", "Active Demand 3", "Phase C active power demand", Frequency.medium),
    KnownElement("reactive_demand", "var", "Reactive Demand", "Reactive power demand", Frequency.medium),
    KnownElement("reactive_demand1", "var", "Reactive Demand 1", "Phase A reactive power demand", Frequency.medium),
    KnownElement("reactive_demand2", "var", "Reactive Demand 2", "Phase B reactive power demand", Frequency.medium),
    KnownElement("reactive_demand3", "var", "Reactive Demand 3", "Phase C reactive power demand", Frequency.medium),
    KnownElement("apparent_demand", "VA", "Apparent Demand", "Apparent power demand", Frequency.medium),
    KnownElement("current_demand", "A", "Current Demand", "Line current demand", Frequency.medium),
    KnownElement("import_demand", "W", "Import Demand", "Import active power demand", Frequency.medium),
    KnownElement("export_demand", "W", "Export Demand", "Export active power demand", Frequency.medium),
    KnownElement("max_demand", "W", "Maximum Demand", "Maximum active power demand", Frequency.medium),
    KnownElement("max_reactive_demand", "var", "Maximum Reactive Demand", "Maximum reactive power demand", Frequency.medium),
    KnownElement("max_apparent_demand", "VA", "Maximum Apparent Demand", "Maximum apparent power demand", Frequency.medium),
    KnownElement("max_current_demand", "A", "Maximum Current Demand", "Maximum line current demand", Frequency.medium),
    KnownElement("max_import_demand", "W", "Maximum Import Demand", "Maximum import active power demand", Frequency.medium),
    KnownElement("max_export_demand", "W", "Maximum Export Demand", "Maximum export active power demand", Frequency.medium),
    KnownElement("min_demand", "W", "Minimum Demand", "Minimum active power demand", Frequency.medium),
];

enum KnownElement[] g_Battery_elements = [
    KnownElement("soc", "%", "State of Charge", null, Frequency.high),
    KnownElement("soh", "%", "State of Health", null, Frequency.low),
//    KnownElement("mode", "BatteryMode", "Battery Mode", "Current battery operating mode", Frequency.high), // TODO: move enum and hook up
    KnownElement("temp", "°C", "Temperature", "Average/representative battery temperature", Frequency.low),
    KnownElement("low_battery", "Boolean", "Low Battery Warning", null, Frequency.medium),
    KnownElement("remain_capacity", "Ah", "Remaining Capacity", null, Frequency.realtime),
    KnownElement("full_capacity", "Ah", "Full Capacity", null, Frequency.low),
    KnownElement("cycle_count", "Count", "Charge Cycles", "Number of charge cycles completed", Frequency.low),
    KnownElement("max_charge_current", "A", "Max Charge Current", "Maximum realtime charge current", Frequency.realtime),
    KnownElement("max_discharge_current", "A", "Max Discharge Current", "Maximum realtime discharge current", Frequency.realtime),
    KnownElement("max_charge_power", "W", "Max Charge Power", "Maximum realtime charge power", Frequency.realtime),
    KnownElement("max_discharge_power", "W", "Max Discharge Power", "Maximum realtime discharge power", Frequency.realtime),
    // cell voltages/temps
    KnownElement("mosfet_temp", "°C", "MOSFET Temperature", null, Frequency.low),
    KnownElement("env_temp", "°C", "Environment Temperature", null, Frequency.low),
    // energy-management setpoints (optional; writable; tracked by the energy app)
    KnownElement("target_state", "%", "Target SOC", "SOC target the BMS/inverter should aim for; the energy app may shift this throughout the day", Frequency.high),
    KnownElement("min_state", "%", "Min SOC", "SOC floor below which the BMS must not discharge regardless of load demand", Frequency.high),
//    KnownElement("warning_flag", "Bitfield", "Warning Flags", "Battery warning flags", Frequency.high),
//    KnownElement("protection_flag", "Bitfield", "Protection Flags", "Battery protection flags", Frequency.high),
//    KnownElement("status_fault_flag", "Bitfield", "Status/Fault Flags", "Battery status/fault flags", Frequency.high),
//    KnownElement("balance_status", "Bitfield", "Cell Balance Status", "Battery cell balance status", Frequency.high),
];

enum KnownElement[] g_BatteryConfig_elements = [
    KnownElement("topology", null, "Battery Topology", "Battery arrangement description", Frequency.constant),
    KnownElement("pack_count", null, "Pack Count", "Number of battery packs/modules", Frequency.constant),
    KnownElement("packs_series", null, "Packs in Series", "Number of battery packs in series", Frequency.constant),
    KnownElement("packs_parallel", null, "Packs in Parallel", "Number of battery packs in parallel", Frequency.constant),
    KnownElement("cell_count", null, "Cell Count", "Total number of cells in the pack", Frequency.constant),
    KnownElement("cells_series", null, "Cells in Series", "Number of cells in series in the pack", Frequency.constant),
    KnownElement("cells_parallel", null, "Cells in Parallel", "Number of cells in parallel in the pack", Frequency.constant),
    KnownElement("cell_chemistry", null, "Cell Chemistry", "Battery cell chemistry type", Frequency.constant),
    KnownElement("voltage_min", "V", "Minimum Voltage", "Minimum allowable pack voltage", Frequency.constant),
    KnownElement("voltage_max", "V", "Maximum Voltage", "Maximum allowable pack voltage", Frequency.constant),
    KnownElement("cell_voltage_min", "V", "Minimum Cell Voltage", "Minimum allowable cell voltage", Frequency.constant),
    KnownElement("cell_voltage_max", "V", "Maximum Cell Voltage", "Maximum allowable cell voltage", Frequency.constant),
    KnownElement("design_capacity", "Ah", "Design Capacity", "Design/nominal battery capacity", Frequency.constant),
    KnownElement("rated_energy", "Wh", "Rated Energy Capacity", "Rated energy capacity of the battery pack", Frequency.constant),
    KnownElement("max_charge_current", "A", "Max Charge Current", "Maximum continuous charge current", Frequency.constant),
    KnownElement("max_discharge_current", "A", "Max Discharge Current", "Maximum continuous discharge current", Frequency.constant),
    KnownElement("peak_charge_current", "A", "Peak Charge Current", "Peak charge current (short duration)", Frequency.constant),
    KnownElement("peak_discharge_current", "A", "Peak Discharge Current", "Peak discharge current (short duration)", Frequency.constant),
    KnownElement("max_charge_power", "W", "Max Charge Power", null, Frequency.constant),
    KnownElement("max_discharge_power", "W", "Max Discharge Power", null, Frequency.constant),
    KnownElement("temp_min_charge", "°C", "Min Charging Temperature", "Minimum allowable charging temperature", Frequency.constant),
    KnownElement("temp_max_charge", "°C", "Max Charging Temperature", "Maximum allowable charging temperature", Frequency.constant),
    KnownElement("temp_min_discharge", "°C", "Min Discharging Temperature", "Minimum allowable discharging temperature", Frequency.constant),
    KnownElement("temp_max_discharge", "°C", "Max Discharging Temperature", "Maximum allowable discharging temperature", Frequency.constant),
];

enum KnownElement[] g_Solar_elements = [
//    KnownElement("state", "PVState", "PV State", "Current solar PV state", Frequency.high), // TODO: move enum and hook up
//    KnownElement("mode", "PVModes", "Operating Mode", "Current solar PV operating mode", Frequency.high), // TODO: move enum and hook up
    KnownElement("temp", "°C", "Temperature", "Panel/module temperature", Frequency.low),
    KnownElement("efficiency", "%", "Efficiency", "MPPT/conversion efficiency", Frequency.medium),
];

enum KnownElement[] g_SolarConfig_elements = [
    KnownElement("panel_count", null, "Panel Count", "Total number of panels in the array", Frequency.constant),
    KnownElement("string_count", null, "String Count", "Number of strings in the array", Frequency.constant),
    KnownElement("topology", null, "Array Topology", "Array arrangement description", Frequency.constant),
    KnownElement("rated_power", "W", "Rated Power", "Panel rated power (Wp)", Frequency.constant),
    KnownElement("voltage_mpp", "V", "Voltage at MPP", "Voltage at maximum power point", Frequency.constant),
    KnownElement("current_mpp", "A", "Current at MPP", "Current at maximum power point", Frequency.constant),
    KnownElement("voltage_oc", "V", "Open Circuit Voltage", null, Frequency.constant),
    KnownElement("current_sc", "A", "Short Circuit Current", null, Frequency.constant),
    KnownElement("temp_coeff_power", "%/°C", "Temperature Coefficient of Power", null, Frequency.constant),
    KnownElement("temp_coeff_voltage", "V/°C", "Temperature Coefficient of Voltage", null, Frequency.constant),
];

enum KnownElement[] g_Inverter_elements = [
    KnownElement("state", null, "Inverter State", "Operating state", Frequency.high),
    KnownElement("events", null, "Event Flags", "Active fault/event flags (bitfield)", Frequency.high),
//    KnownElement("mode", "???", "Inverter Mode", "Current inverter operating mode", Frequency.high),
    KnownElement("temp", "°C", "Temperature", "Inverter temperature (representative)", Frequency.low),
    KnownElement("heatsink_temp", "°C", "Heatsink Temperature", "Heatsink temperature (closest to die)", Frequency.low),
    KnownElement("cabinet_temp", "°C", "Cabinet Temperature", "Cabinet/ambient temperature inside the enclosure", Frequency.low),
    KnownElement("transformer_temp", "°C", "Transformer Temperature", "Transformer temperature (transformer-based inverters)", Frequency.low),
    KnownElement("rated_power", "W", "Rated Power", "Inverter rated output power", Frequency.constant),
    KnownElement("efficiency", "%", "Efficiency", "Current conversion efficiency", Frequency.high),
    KnownElement("bus_voltage", "V", "DC Bus Voltage", null, Frequency.realtime),
];

enum KnownElement[] g_InverterConfig_elements = [
    KnownElement("rated_power", "W", "Rated Power", "Rated active power output", Frequency.constant),
    KnownElement("rated_apparent", "VA", "Rated Apparent Power", "Rated apparent power output", Frequency.constant),
    KnownElement("rated_current", "A", "Rated Current", "Rated AC current", Frequency.constant),
    KnownElement("rated_reactive_inject", "var", "Rated Reactive Injection", "Maximum reactive output when injecting (over-excited / leading)", Frequency.constant),
    KnownElement("rated_reactive_absorb", "var", "Rated Reactive Absorption", "Maximum reactive output when absorbing (under-excited / lagging)", Frequency.constant),
    KnownElement("pf_over_excited", "1", "Min PF Over-Excited", "Minimum power factor when over-excited (leading)", Frequency.constant),
    KnownElement("pf_under_excited", "1", "Min PF Under-Excited", "Minimum power factor when under-excited (lagging)", Frequency.constant),
    KnownElement("voltage_nominal", "V", "Nominal Voltage", "Nominal AC line voltage", Frequency.constant),
    KnownElement("voltage_min", "V", "Minimum Voltage", "Minimum operational AC line voltage", Frequency.constant),
    KnownElement("voltage_max", "V", "Maximum Voltage", "Maximum operational AC line voltage", Frequency.constant),
    KnownElement("intentional_islanding", null, "Intentional Islanding Modes", "Bitfield of supported intentional islanding categories", Frequency.constant),
];

enum KnownElement[] g_EVSE_elements = [
//    KnownElement("state", "J1772PilotState", "EVSE State", "Current J1772 pilot state", Frequency.high), // TODO: ...
//    KnownElement("error", "Bitfield", "Error Flags", "EVSE error flags", Frequency.high),
    KnownElement("connected", "Boolean", "Vehicle Connected", null, Frequency.medium),
    KnownElement("session_energy", "Wh", "Session Energy", "Energy delivered in current charging session", Frequency.low),
    KnownElement("lifetime_energy", "Wh", "Lifetime Energy", "Total energy delivered by the EVSE", Frequency.low),
];

enum KnownElement[] g_Port_elements = [
    KnownElement("role", null, "Port Role", "Stable electrical terminal role", Frequency.constant),
    KnownElement("flow", null, "Flow Domain", "consume | supply | bidirectional", Frequency.constant),
    KnownElement("circuit", null, "Circuit", "Connected circuit name", Frequency.high),
    KnownElement("capacity", "A", "Capacity", "Port current limit", Frequency.constant),
    KnownElement("closed", "Boolean", "Closed", "Electrical continuity state", Frequency.high),
    KnownElement("phase", null, "Meter Phase", "Per-phase meter slot", Frequency.constant),
    KnownElement("meter_sign", null, "Meter Sign", "normal | inverted", Frequency.constant),
];

enum KnownElement[] g_Vehicle_elements = [
    KnownElement("vin", null, "Vehicle Identification Number", null, Frequency.constant),
    KnownElement("soc", "%", "State of Charge", null, Frequency.medium),
    KnownElement("range", "km", "Remaining Range", null, Frequency.medium),
    KnownElement("battery_capacity", "kWh", "Battery Capacity", null, Frequency.constant),
];

enum KnownElement[] g_PowerControl_elements = [
    KnownElement("kind", null, "Control Kind", "autonomous | discrete | continuous | staged", Frequency.constant),
    KnownElement("direction", null, "Direction", "consume | produce | bidirectional", Frequency.constant),
    KnownElement("unit", null, "Setpoint Unit", "A | W | percent | nameplate_fraction", Frequency.constant),
    KnownElement("min", null, "Minimum Setpoint", "Minimum non-zero setpoint in `unit`", Frequency.constant),
    KnownElement("max", null, "Maximum Setpoint", "Maximum setpoint in `unit`", Frequency.constant),
    KnownElement("step", null, "Setpoint Step", "Resolution of setpoint changes in `unit`", Frequency.constant),
    KnownElement("setpoint", null, "Setpoint", "The actuator value; type depends on kind/unit", Frequency.realtime),
    KnownElement("can_disable", "Boolean", "Can Disable", "False for devices that cannot be cleanly turned off", Frequency.constant),
    KnownElement("min_on_time", "s", "Min On Time", "Minimum duration the device must remain on after being turned on", Frequency.constant),
    KnownElement("min_off_time", "s", "Min Off Time", "Minimum duration the device must remain off after being turned off", Frequency.constant),
    KnownElement("min_dwell", "s", "Min Dwell", "Minimum time between setpoint changes", Frequency.constant),
    KnownElement("max_cycles_per_hour", "Count", "Max Cycles per Hour", "Cap on on-off transitions per hour", Frequency.constant),
    KnownElement("ramp_rate", null, "Ramp Rate", "Maximum rate of setpoint change in `unit`/s", Frequency.constant),
    KnownElement("command_latency", "s", "Command Latency", "Typical command-to-effect lag (informational)", Frequency.constant),
    KnownElement("autonomous_mode", null, "Autonomous Mode", "track_meter | schedule | weather | unknown (when kind=autonomous)", Frequency.constant),
];

enum KnownElement[] g_WaterHeater_elements = [
    KnownElement("temperature", "°C", "Temperature", "Current water temperature", Frequency.high),
    KnownElement("target_temperature", "°C", "Target Temperature", "Normal heating setpoint", Frequency.high),
    KnownElement("min_temperature", "°C", "Min Temperature", "Comfort floor for hot water availability", Frequency.constant),
    KnownElement("super_temperature", "°C", "Super Temperature", "Opportunistic ceiling for super-heating when surplus energy is available", Frequency.constant),
    KnownElement("state", null, "Heater State", "Heating/idle/error", Frequency.high),
    KnownElement("mode", null, "Operating Mode", "Normal/vacation/boost/etc", Frequency.constant),
    KnownElement("volume", "L", "Tank Volume", "Tank capacity (informational)", Frequency.constant),
];

enum KnownElement[] g_Switch_elements = [
    KnownElement("switch", "Boolean", "Switch State", null, Frequency.realtime),
    KnownElement("type", null, "Switch Type", "Load hint: light | outlet | power | fan", Frequency.constant),
    KnownElement("timer", "s", "Timer", "Timer value", Frequency.high),
    KnownElement("direction", null, "Direction", "consume | produce | bidirectional", Frequency.constant),
    KnownElement("nameplate_power", "W", "Nameplate Power", "Known nominal load when on", Frequency.constant),
    KnownElement("min_on_time", "s", "Min On Time", "Minimum duration the switch must remain on after being turned on", Frequency.constant),
    KnownElement("min_off_time", "s", "Min Off Time", "Minimum duration the switch must remain off after being turned off", Frequency.constant),
    KnownElement("min_dwell", "s", "Min Dwell", "Minimum time between transitions", Frequency.constant),
    KnownElement("max_cycles_per_hour", "Count", "Max Cycles per Hour", "Cap on on-off cycles per hour (relay-protection)", Frequency.constant),
    KnownElement("command_latency", "s", "Command Latency", "Typical command-to-effect lag (informational)", Frequency.constant),
    KnownElement("can_disable", "Boolean", "Can Disable", "False for switches that accept commands but cannot be cleanly turned off", Frequency.constant),
];

enum KnownElement[] g_Light_elements = g_Switch_elements ~ [
    KnownElement("level", "%", "Level", "Brightness", Frequency.realtime),
    KnownElement("cct", "K", "Colour Temperature", null, Frequency.realtime),
    KnownElement("min_cct", "K", "Min Colour Temperature", null, Frequency.constant),
    KnownElement("max_cct", "K", "Max Colour Temperature", null, Frequency.constant),
    KnownElement("colour", null, "Colour", null, Frequency.realtime),
    KnownElement("channels", null, "Channels", "The colour dies, in R G B W C order", Frequency.constant),
    KnownElement("effect", null, "Effect", "none | blink | fast_blink | breathe | flash | rainbow", Frequency.realtime),
    KnownElement("indicate", null, "Indicate", "Override of the output while not none; same values as effect", Frequency.realtime),
    KnownElement("indicate_colour", null, "Indicate Colour", null, Frequency.realtime),
    KnownElement("pulse", "Boolean", "Pulse", "Each write briefly inverts a steady output", Frequency.realtime),
];

enum KnownElement[] g_Button_elements = [
    KnownElement("mode", null, "Button Mode", "momentary | latching", Frequency.constant),
    KnownElement("state", "Boolean", "Button State", "Pressed, or the switch position", Frequency.realtime),
    KnownElement("event", null, "Button Event", "click | double | triple | hold | release", Frequency.realtime),
];

enum KnownElement[] g_ContactSensor_elements = [
    KnownElement("open", "Boolean", "Open State", "Open/closed state of the sensor", Frequency.realtime),
    KnownElement("alarm", "Boolean", "Alarm Status", "Alarm status of the sensor", Frequency.realtime),
    KnownElement("tamper", "Boolean", "Tamper Detection", "Tamper detection status", Frequency.high),
];

enum KnownElement[] g_ModbusConfig_elements = [
    KnownElement("address", null, "Modbus Address", "Modbus slave address (1-247)", Frequency.configuration),
    KnownElement("baud_rate", null, "Baud Rate", "Serial baud rate", Frequency.configuration),
    KnownElement("parity", null, "Parity", "Serial parity setting", Frequency.configuration),
    KnownElement("stop_bits", null, "Stop Bits", "Number of stop bits", Frequency.configuration),
];

enum KnownElement[] g_EthernetConfig_elements = [
    KnownElement("dhcp_enabled", "Boolean", "DHCP Enabled", "DHCP enable/disable", Frequency.configuration),
    KnownElement("ip_address", null, "IP Address", "Static IPv4 address", Frequency.configuration),
    KnownElement("gateway", null, "Default Gateway", "Default gateway", Frequency.configuration),
    KnownElement("dns_primary", null, "Primary DNS Server", "Primary DNS server address", Frequency.configuration),
    KnownElement("dns_secondary", null, "Secondary DNS Server", "Secondary DNS server address", Frequency.configuration),
    KnownElement("hostname", null, "Hostname", "Device hostname", Frequency.configuration),
];

enum KnownElement[] g_WifiConfig_elements = [
    KnownElement("ssid", null, "SSID", "Target network SSID", Frequency.configuration),
    KnownElement("password", null, "Password", "Wi-Fi password/key", Frequency.configuration),
    KnownElement("security", null, "Security Mode", "Wi-Fi security mode", Frequency.configuration),
    KnownElement("dhcp_enabled", "Boolean", "DHCP Enabled", "DHCP enable/disable", Frequency.configuration),
    KnownElement("ip_address", null, "IP Address", "Static IPv4 address", Frequency.configuration),
    KnownElement("gateway", null, "Default Gateway", "Default gateway", Frequency.configuration),
];

enum KnownElement[] g_CellularConfig_elements = [
    KnownElement("apn", null, "APN", "Access point name", Frequency.configuration),
    KnownElement("username", null, "Username", "APN username", Frequency.configuration),
    KnownElement("password", null, "Password", "APN password", Frequency.configuration),
    KnownElement("pin", null, "SIM PIN", "SIM PIN code", Frequency.configuration),
];

enum KnownElement[] g_ZigbeeConfig_elements = [
];


unittest
{
    static immutable KnownElements[] templates = g_well_known_elements;
    foreach (ref t; templates)
    {
        foreach (ref known; t.elements)
        {
            Element e;
            e.id = known.id.make_string();
            fill_known_element(&e, t.name);
            assert(e.name[] == known.name);
            assert(e.desc[] == known.desc);
            assert(e.display_unit[] == known.units);
        }
    }

    Element e;
    e.id = StringLit!"voltage";
    fill_known_element(&e, "NoSuchTemplate");
    assert(e.name.empty);
    e.name = StringLit!"Mine";
    fill_known_element(&e, "EnergyMeter");
    assert(e.name[] == "Mine" && e.display_unit[] == "V");
    e.id = StringLit!"no_such_element";
    e.desc = String();
    fill_known_element(&e, "EnergyMeter");
    assert(e.desc.empty);
}
