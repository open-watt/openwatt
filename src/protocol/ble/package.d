module protocol.ble;

version (ble):

import urt.conv;
import urt.log;
import urt.map;
import urt.mem;
import urt.string;
import urt.time;
import urt.util;
import urt.uuid;

import manager;
import manager.collection;
import manager.config : ConfItem;
import manager.console;
import manager.plugin;
import manager.profile;
import manager.sample.spec : stream_le_context;

import router.iface;
import router.iface.mac;
import router.iface.packet;

import protocol.ble.att;
import protocol.ble.client;
import protocol.ble.device;
import protocol.ble.iface;
import protocol.ble.binding;
import protocol.ble.stream;

nothrow @nogc:


package __gshared uint ble_section_kind;
package __gshared uint bthome_section_kind;

struct BLEModule
{
    mixin DeclareStaticModule!"protocol.ble";
    static __gshared BLEModule module_state;
nothrow @nogc:

    alias log = Log!"ble";

    Map!(MACAddress, BLEAdvEntry*) devices;

    void init()
    {
        _service_doorbell = register_doorbell(&service_radios, EventPriority.bulk);
        register_packet_codec!BLEFrame();
        register_frame_handler(PacketType.ble, &on_ble_frame);

        ble_section_kind = register_profile_section("ble", &this);
        bthome_section_kind = register_profile_section("bthome", &this);

        g_app.console.register_collection!BLEClient();
        g_app.console.register_collection!BLEBinding();
        g_app.console.register_collection!BLESerialStream();
        g_app.console.register_command!(print_devices, "print")("/protocol/ble/device", &this);
        g_app.console.register_command!(cmd_read, "read")("/protocol/ble/client", &this);
        g_app.console.register_command!(cmd_gatt, "gatt")("/protocol/ble/client", &this);
    }

    uint element_size(uint kind)
        => kind == bthome_section_kind ? ElementDesc_BTHome.sizeof : ElementDesc_BLE.sizeof;

    void count_element(uint, ref const ConfItem, ref ProfileSize) {}

    bool parse_element(uint kind, ref const ConfItem item, void[] slot, ref ProfileBuilder b)
    {
        const(char)[] tail = item.value;
        if (kind == bthome_section_kind)
        {
            auto obj = cast(ElementDesc_BTHome*)slot.ptr;
            *obj = ElementDesc_BTHome.init;
            auto id = tail.split!',';
            auto occurrence = tail.split!',';
            auto type = tail.split!','.unQuote;
            size_t id_taken, occurrence_taken;
            ulong code = id.parse_uint_with_base(&id_taken);
            ulong index = occurrence.parse_uint_with_base(&occurrence_taken);
            ubyte length;
            ushort desc;
            if (!id_taken || id_taken != id.length || !code || code > ubyte.max ||
                !occurrence_taken || occurrence_taken != occurrence.length || index > ubyte.max ||
                tail.length || !b.compile_value(type, null, stream_le_context, desc, length) || length != bthome_width(cast(ubyte)code))
            {
                writeWarning("Invalid BTHome mapping for ", b.element_id, ": ", item.value);
                return false;
            }
            obj.id = cast(ubyte)code;
            obj.occurrence = cast(ubyte)index;
            b.access(manager.profile.Access.read);
            obj.desc = desc;
            return true;
        }

        ElementDesc_BLE* ble = cast(ElementDesc_BLE*)slot.ptr;
        *ble = ElementDesc_BLE.init;

        const(char)[] service = tail.split!',';
        const(char)[] char_field = tail.split!',';
        const(char)[] char_uuid = char_field.split!'(';
        const(char)[] type = tail.split!','.unQuote;
        const(char)[] units = tail.split!','.unQuote;

        if (!parse_ble_uuid(service, ble.service_uuid))
        {
            writeWarning("Invalid BLE service UUID: ", service);
            return false;
        }
        if (!parse_ble_uuid(char_uuid, ble.char_uuid))
        {
            writeWarning("Invalid BLE characteristic UUID: ", char_uuid);
            return false;
        }

        if (char_field.length)
        {
            if (char_field[$-1] != ')')
            {
                writeWarning("Invalid BLE characteristic offset: ", char_field);
                return false;
            }
            char_field = char_field[0 .. $-1].trimBack;
            size_t taken;
            ulong offset = char_field.parse_uint_with_base(&taken);
            if (taken != char_field.length || offset > ubyte.max)
            {
                writeWarning("Invalid BLE characteristic offset: ", char_field);
                return false;
            }
            ble.offset = cast(ubyte)offset;
        }

        if (!b.compile_value(type, units, stream_le_context, ble.desc, ble.length))
            return false;
        if (ble.length == 0)
        {
            writeWarning("Unsized string requires a framed BLE profile hook: ", b.element_id);
            ble.desc = ushort.max;
            return false;
        }
        b.access(manager.profile.Access.read);
        return true;
    }

    void update()
    {
        Collection!BLEClient().update_all();
        expire_devices();
    }

    void request_service()
    {
        ring(_service_doorbell);
    }

    void on_ble_frame(Packet* p, BaseInterface iface)
    {
        scope (exit) packet_free(p);
        ref f = p.hdr!BLEFrame;

        if (f.kind == BLEFrameKind.advert)
        {
            switch (f.code)
            {
                case BLEAdvPDU.adv_ind:
                case BLEAdvPDU.adv_nonconn_ind:
                case BLEAdvPDU.adv_scan_ind:
                case BLEAdvPDU.adv_direct_ind:
                case BLEAdvPDU.scan_rsp:
                    on_advert(f.src, f.rssi,
                        f.code == BLEAdvPDU.adv_ind,
                        f.code == BLEAdvPDU.scan_rsp,
                        cast(const(ubyte)[])p.data);
                    break;
                default:
                    // connect_ind targets an advertisement source, not a client
                    break;
            }
            return;
        }

        foreach (c; Collection!BLEClient().values)
        {
            if (c.local_mac == f.dst)
            {
                c.incoming_frame(p, iface);
                return;
            }
        }
    }

    void on_advert(MACAddress addr, short rssi, bool connectable, bool is_scan_response, const(ubyte)[] payload)
    {
        MonoTime now = getTime();

        BLEAdvEntry** pp = addr in devices;
        BLEAdvEntry* dev = pp ? *pp : null;

        bool is_new = dev is null;
        if (is_new)
        {
            dev = alloc!BLEAdvEntry;
            dev.addr = addr;
            devices[addr] = dev;
        }

        bool had_name = !dev.name.empty;
        dev.rssi = rssi;
        dev.last_seen = now;
        if (connectable)
            dev.connectable = true;

        // always parse - ADV_IND and SCAN_RSP carry different data
        auto data = dev.parse_ad_payload(payload);
        foreach (binding; Collection!BLEBinding().values)
            if (binding.running && binding.peer == addr)
                binding.on_advert(data, rssi);

        if (is_new)
        {
            if (!dev.name.empty)
                log.debug_("discovered ", addr, " '", dev.name[], "'");
            else if (dev.has_company)
                log.debugf("discovered {0} mfr:{1,04x}", addr, dev.company_id);
            else
                log.debug_("discovered ", addr);
        }
        else if (!had_name && !dev.name.empty)
            log.debug_("identified ", addr, " as '", dev.name[], "'");
    }

    import manager.console.session : Session;

    void cmd_read(Session session, BLEClient client, ushort handle)
    {
        if (!client.running)
        {
            session.write_line("client not connected");
            return;
        }
        if (!client.read(handle))
        {
            session.write_line("read rejected");
            return;
        }
        session.write_line("read submitted");
    }

    void cmd_gatt(Session session, BLEClient client)
    {
        if (!client.discovery_complete)
        {
            session.write_line("GATT discovery incomplete");
            return;
        }

        const(GattService)[] services = client.services;
        const(GattChar)[] chars = client.characteristics;

        session.writef("mtu={0}, {1} services, {2} characteristics\n", client.att_mtu, services.length, chars.length);

        foreach (i, ref svc; services)
        {
            session.writef("\nservice {0}  handles 0x{1,04x}-0x{2,04x}\n", svc.uuid, svc.start, svc.end);
            session.write_line("  VALUE   DECL    CCCD    PROPS     UUID");

            foreach (ref c; chars)
            {
                if (c.service != i)
                    continue;

                char[8] props = void;
                render_gatt_props(c.props, props);

                session.writef("  0x{0,04x}  0x{1,04x}  ", c.value_handle, c.decl);
                if (c.cccd)
                    session.writef("0x{0,04x}  ", c.cccd);
                else
                    session.write("-       ");
                session.writef("{0}  {1}\n", props[], c.uuid);
            }
        }
    }

    CommandState print_devices(Session session)
    {
        import urt.mem.temp : tconcat, tformat;
        import manager.console.table : print_table, Table;

        if (devices.length == 0)
        {
            session.write_line("No BLE devices discovered");
            return null;
        }

        Table table;
        table.add_column("address");
        table.add_column("rssi", Table.TextAlign.right);
        table.add_column("name");
        table.add_column("info");
        foreach (dev; devices.values)
        {
            table.add_row();
            table.cell(tconcat(dev.addr));
            table.cell(tconcat(dev.rssi));
            table.cell(dev.name[]);
            const(char)[] info = dev.connectable ? "conn" : "";
            if (dev.has_company)
                info = tformat("{0}{1}mfr:{2,04x}", info, info.length ? " " : "", dev.company_id);
            foreach (svc; dev.service_uuids_16[])
                info = tformat("{0}{1}svc:{2,04x}", info, info.length ? " " : "", svc);
            table.cell(info);
        }
        return print_table(session, table);
    }

private:

    static void service_radios(MonoTime)
    {
        foreach (radio; Collection!BLEInterface().values)
            radio.service();
    }

    void expire_devices()
    {
        MonoTime now = getTime();
        // can't remove during iteration, collect keys first
        MACAddress[32] expired = void;
        uint num_expired;

        foreach (dev; devices.values)
        {
            if (now - dev.last_seen > ble_advert_ttl.seconds)
            {
                if (num_expired < expired.length)
                    expired[num_expired++] = dev.addr;
            }
        }

        foreach (i; 0 .. num_expired)
        {
            if (auto pp = expired[i] in devices)
            {
                auto dev = *pp;
                if (!dev.name.empty)
                    log.debug_("lost ", expired[i], " '", dev.name[], "'");
                else
                    log.debug_("lost ", expired[i]);
                free(dev);
            }
            devices.remove(expired[i]);
        }
    }
}

__gshared ubyte _service_doorbell;

void request_ble_service_from_ready()
{
    ring_from_isr(_service_doorbell);
}

private:

// bit order matches GattProps; W is a write request, C a write command
void render_gatt_props(ubyte props, ref char[8] buf) pure
{
    static immutable char[8] letters = ['B', 'R', 'C', 'W', 'N', 'I', 'A', 'E'];
    foreach (i; 0 .. 8)
        buf[i] = (props & (1 << i)) ? letters[i] : '-';
}

package bool parse_ble_uuid(const(char)[] str, out GUID guid) pure
{
    if (guid.fromString(str) == 36)
        return str.length == 36;

    const(char)[] hex = str;
    if (hex.length >= 2 && hex[0] == '0' && (hex[1] == 'x' || hex[1] == 'X'))
        hex = hex[2 .. $];

    size_t taken;
    ulong value = parse_uint(hex, &taken, 16);
    if ((taken != 4 && taken != 8) || taken != hex.length)
        return false;

    guid.data1 = cast(uint)value;
    guid.data2 = 0x0000;
    guid.data3 = 0x1000;
    guid.data4 = [0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB];
    return true;
}

unittest
{
    GUID guid;
    assert(parse_ble_uuid("180F", guid) && guid.data1 == 0x180F);
    assert(parse_ble_uuid("0x2A19", guid) && guid.data1 == 0x2A19);
    assert(!parse_ble_uuid("180G", guid));
}
