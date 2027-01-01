module protocol.ble;

version (ble):

import urt.array : Array;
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

        g_app.console.register_collection!BLEClient();
        g_app.console.register_collection!BLEClientBinding();
        g_app.console.register_collection!BLESerialStream();
        g_app.console.register_command!(print_devices, "print")("/protocol/ble/device", &this);
        g_app.console.register_command!(cmd_read, "read")("/protocol/ble/client", &this);
        g_app.console.register_command!(cmd_gatt, "gatt")("/protocol/ble/client", &this);
    }

    uint element_size(uint)
        => cast(uint)ElementDesc_BLE.sizeof;

    void count_element(uint, ref const ConfItem, ref ProfileSize) {}

    bool parse_element(uint kind, ref const ConfItem item, void[] slot, ref ProfileBuilder b)
    {
        const(char)[] tail = item.value;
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
        return true;
    }

    void update()
    {
        Collection!BLEClient().update_all();
        expire_devices(getTime());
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
        dev.parse_ad_payload(payload);

        if (is_new)
        {
            foreach (printer; _printers[])
                printer.pending ~= addr;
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
        return alloc!DevicePrint(session, &this);
    }

private:
    Array!DevicePrint _printers;

    static final class DevicePrint : CommandState
    {
    nothrow @nogc:
        BLEModule* owner;
        Array!MACAddress pending;
        BLEScan scan;

        this(Session session, BLEModule* owner)
        {
            super(session);
            this.owner = owner;
            foreach (addr; owner.devices.keys)
                pending ~= addr;
            owner._printers ~= this;
            scan.start();
            session.write_line("ADDRESS            RSSI  NAME  INFO");
        }

        ~this()
        {
            request_cancel();
        }

        override void request_cancel()
        {
            if (!owner)
                return;
            scan.stop();
            owner._printers.remove_first(this);
            owner = null;
        }

        override CommandCompletionState update()
        {
            if (!owner)
                return CommandCompletionState.cancelled;
            size_t count;
            foreach (ref addr; pending[])
            {
                if (session.output_busy)
                    break;
                if (auto dev = addr in owner.devices)
                    print_device(*dev);
                ++count;
            }
            if (count)
                pending.remove(0, count);
            return CommandCompletionState.in_progress;
        }

    private:
        void print_device(BLEAdvEntry* dev)
        {
            import urt.string.format : Format;

            MutableString!0 line;
            line.append(dev.addr, "  ", Format(dev.rssi, "4"), "  ");
            foreach (c; dev.name[])
                line ~= c < ' ' || c == 127 ? '?' : c;
            line ~= ' ';
            if (dev.connectable)
                line ~= " conn";
            if (dev.has_company)
                line.append(" mfr:", Format(dev.company_id, "04x"));
            foreach (ref svc; dev.service_uuids_16[])
                line.append(" svc:", Format(svc, "04x"));
            session.write_line(line[]);
        }
    }

    static void service_radios(MonoTime)
    {
        foreach (radio; Collection!BLEInterface().values)
            radio.service();
    }

    void expire_devices(MonoTime now)
    {
        // can't remove during iteration, collect keys first
        MACAddress[32] expired = void;
        uint num_expired;

        foreach (dev; devices.values)
        {
            if (now - dev.last_seen >= ble_advert_ttl.seconds)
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
                foreach (printer; _printers[])
                {
                    foreach (j, ref addr; printer.pending[])
                    {
                        if (addr == dev.addr)
                        {
                            printer.pending.remove(j);
                            break;
                        }
                    }
                }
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

unittest
{
    import manager.base : CID, ObjectFlags;

    BLEModule ble;
    auto console = alloc!Console(null, StringLit!"test.ble");
    scope (exit) free(console);
    auto session = alloc!StringSession(CID(1), ObjectFlags.disabled, *console);
    scope (exit) free(session);
    MACAddress a = MACAddress(1, 2, 3, 4, 5, 6);
    MACAddress b = MACAddress(2, 2, 3, 4, 5, 6);
    const ubyte[8] fields = [3, 0xFF, 0xAB, 0x00, 3, 0x03, 0x0F, 0x18];
    ble.on_advert(a, -41, true, false, fields);
    auto command = ble.print_devices(session);
    assert(command.update() == CommandCompletionState.in_progress);
    assert(session.getOutput().contains(" -41    conn mfr:00ab svc:180f"));
    session.clearOutput();
    ble.on_advert(a, -42, true, false, null);
    ble.on_advert(b, -51, true, false, null);
    command.update();
    assert(!session.getOutput().contains("-42") && session.getOutput().contains("-51"));
    session.clearOutput();
    ble.expire_devices(getTime() + ble_advert_ttl.seconds);
    assert(!ble.devices.length);
    ble.on_advert(a, -43, true, false, null);
    command.update();
    assert(session.getOutput().contains("-43"));
    command.request_cancel();
    assert(command.update() == CommandCompletionState.cancelled && !ble._printers.length);
    free(command);
    free(ble.print_devices(session));
    assert(!ble._printers.length);
    ble.expire_devices(getTime() + ble_advert_ttl.seconds);
}
