module router.pcap;

import urt.array;
import urt.endian;
import urt.lifetime;
import urt.log;
import urt.map;
import urt.mem;
import urt.socket : InetAddress, AddressFamily;
import urt.string;
import urt.system;
import urt.time;
import urt.util : align_up, swap;

import manager;
import manager.collection;
import manager.features;
import manager.plugin;
import manager.console;

import router.iface;

version (fs) import fs = manager.fs;

static if (has!"tcp")
    import router.pcap_server;

nothrow @nogc:


enum LinkType : ushort
{
    ETHERNET = 1, // IEEE 802.3 Ethernet
    RAW = 101, // Raw IP; the packet begins with an IPv4 or IPv6 header, with the version field of the header indicating whether it's an IPv4 or IPv6 header
    IPV4 = 228, // Raw IPv4; the packet begins with an IPv4 header
    IPV6 = 229, // Raw IPv6; the packet begins with an IPv6 header
    IEEE802_11 = 105, // IEEE 802.11 wireless LAN
    IEEE802_11_RADIOTAP = 127, // Radiotap link-layer information followed by an 802.11 header
    IEEE802_15_4_WITHFCS = 195, // IEEE 802.15.4 Low-Rate Wireless Networks, with each packet having the FCS at the end of the frame
    IEEE802_15_4_NONASK_PHY = 215, // IEEE 802.15.4 Low-Rate Wireless Networks, with each packet having the FCS at the end of the frame, and with the PHY-level data for the O-QPSK, BPSK, GFSK, MSK, and RCC DSS BPSK PHYs (4 octets of 0 as preamble, one octet of SFD, one octet of frame length + reserved bit) preceding the MAC-layer data (starting with the frame control field)
    IEEE802_15_4_NOFCS = 230, // IEEE 802.15.4 Low-Rate Wireless Network, without the FCS at the end of the frame
    IEEE802_15_4_TAP = 283, // IEEE 802.15.4 Low-Rate Wireless Networks, with a pseudo-header (https://github.com/jkcko/ieee802.15.4-tap/blob/master/IEEE%20802.15.4%20TAP%20Link%20Type%20Specification.pdf) containing TLVs with metadata preceding the 802.15.4 header
    CAN20B = 190, // Controller Area Network (CAN) v. 2.0B
    CAN_SOCKETCAN = 227, // CAN (Controller Area Network) frames, with a pseudo-header (https://www.tcpdump.org/linktypes/LINKTYPE_CAN_SOCKETCAN.html) followed by the frame payload
    I2C_LINUX = 209, // Linux I2C packets (https://www.tcpdump.org/linktypes/LINKTYPE_I2C_LINUX.html)
    LORATAP = 270 // LoRaTap pseudo-header (https://github.com/eriknl/LoRaTap/blob/master/README.md), followed by the payload, which is typically the PHYPayload from the LoRaWan specification
}

struct PcapInterface
{
nothrow @nogc:

    bool open_file(const char[] filename, bool overwrite = false)
    {
        static if (has!"fs")
        {
            if (pcap_file)
                return false;
            pcap_file = LogFile.open(filename, overwrite, queue_limit);
            if (!pcap_file)
                return false;

            auto buffer = Array!ubyte(Reserve, 256);

            SectionHeaderBlock shb;
            buffer ~= shb.as_bytes;

            SystemInfo sysInfo = get_sysinfo();
            buffer.write_option(2, sysInfo.processor); // shb_hardware
            buffer.write_option(3, sysInfo.os_name); // shb_os
            buffer.write_option(4, "OpenWatt"); // shb_userappl
            buffer.write_option(0, null);

            buffer.write_block_len();
            write(buffer[], true);
            return true;
        }
        else
            return false;
    }

    bool open_remote(const char[] remotehost)
    {
        return false;
    }

    void close()
    {
        static if (has!"fs")
        {
            if (!pcap_file)
                return;
            flush();
            pcap_file.close(SectionHeaderBlock.sectionLength.offsetof);
            pcap_file = null;
        }
    }

    bool enable(bool enable)
        => enabled.swap(enable);

    void set_buffer_params(Duration max_time = 0.seconds, size_t max_bytes = 0)
    {
        max_buffer_time = max_time;
        max_buffer_bytes = max_bytes;
    }

    bool subscribe_interface(BaseInterface iface)
    {
        if (iface.pcap_type() == 0)
        {
            iface.log.warning("interface does not support packet capture");
            return false;
        }

        auto filter = PacketFilter(type: PacketType.unknown, direction: cast(PacketDirection)(PacketDirection.incoming | PacketDirection.outgoing));
        iface.subscribe(&packet_handler, filter);
        return true;
    }

    void flush()
    {
        last_update = getTime();

        foreach (ref InterfacePacketBuffer ib; packet_buffers.values)
        {
            if (ib.packet_buffer.empty)
                continue;

            write(ib.packet_buffer[]);
            ib.packet_buffer.clear();
        }
    }

    void write(const void[] data, bool keep = false)
    {
        static if (has!"fs")
        {
            if (pcap_file)
                pcap_file.append(data, keep);
        }
    }

    void update()
    {
        if (getTime() - last_update < max_buffer_time)
            return;
        flush();
    }

private:

    String name;
    Map!(BaseInterface, InterfacePacketBuffer) packet_buffers;

    enum size_t queue_limit = 256 * 1024;

    MonoTime last_update;

    static if (has!"fs")
        LogFile* pcap_file;

    uint next_interface_index = 0;
    bool enabled = true;

    Duration max_buffer_time;
    size_t max_buffer_bytes  = 64 * 1024;

    struct InterfacePacketBuffer
    {
        BaseInterface iface;
        int index = -1;
        ushort linkType;

        Array!ubyte packet_buffer;
    }

    void packet_handler(const(Packet)* p, BaseInterface i, PacketDirection dir, void*)
    {
        write_packet(p, i, dir);
    }

    void write_packet(const(Packet)* p, BaseInterface i, PacketDirection dir)
    {
        import router.iface.ethernet : EthernetStation;

        if (!enabled)
            return;

        InterfacePacketBuffer* ib = packet_buffers.get(i);
        if (!ib)
        {
            ib = packet_buffers.insert(i, InterfacePacketBuffer(i, next_interface_index++, i.pcap_type()));

            // write IDB header...
            auto buffer = Array!ubyte(Reserve, 256);

            InterfaceDescriptionBlock idb;
            idb.linkType = ib.linkType;
            buffer ~= idb.as_bytes;
            buffer.write_option(2, i.name[]); // if_name
            if (auto station = dyn_cast!EthernetStation(i))
                buffer.write_option(6, station.mac.b[]); // if_MACaddr
            ubyte ts = 9; // 6 = microseconds, 9 = nanoseconds
            buffer.write_option(9, (&ts)[0..1]); // if_tsresol
            buffer.write_option(0, null);
            buffer.write_block_len();

            write(buffer[], true);
            buffer.clear();
        }

        size_t packetOffset = ib.packet_buffer.length;
        ulong timestamp = unixTimeNs(cast(SysTime)p.creation_time);

        // write packet block...
        EnhancedPacketBlock epb;
        epb.interfaceID = ib.index;
        epb.timestampHigh = timestamp >> 32;
        epb.timestampLow = cast(uint)timestamp;
//        epb.capturedLength = cast(uint)p.data.length; // write it later
//        epb.originalLength = cast(uint)p.data.length;
        ib.packet_buffer ~= epb.as_bytes;
        size_t capturedLengthOffset = ib.packet_buffer.length - 8;

        uint packetLen;
        i.pcap_write(p, dir, (const void[] packetData) {
            packetLen += cast(uint)packetData.length;
            ib.packet_buffer ~= cast(const ubyte[])packetData;
        });
        ib.packet_buffer.align_block();

        // write capture length...
        ib.packet_buffer[][capturedLengthOffset .. capturedLengthOffset + 4] = packetLen.as_bytes;
        ib.packet_buffer[][capturedLengthOffset + 4 .. capturedLengthOffset + 8] = packetLen.as_bytes;

        // write packet flags:
        uint flags = (dir == PacketDirection.incoming) ? 1 : 2; // 01 = inbound, 10 = outbound

        // 2-4 Reception type (000 = not specified, 001 = unicast, 010 = multicast, 011 = broadcast, 100 = promiscuous)
        if (p.eth.dst.is_broadcast)
            flags |= 3 << 2;
        else if (p.eth.dst.is_multicast)
            flags |= 2 << 2;
        else
            flags |= 1 << 2;
        ib.packet_buffer.write_option(2, flags.as_bytes); // epb_flags

        // epb_dropcount
        // epb_packetid

        ib.packet_buffer.write_option(0, null);
        ib.packet_buffer.write_block_len(packetOffset);

        if (ib.packet_buffer.length > max_buffer_bytes)
            flush();
    }
}


struct PcapModule
{
    mixin DeclareStaticModule!"manager.pcap";
    static __gshared PcapModule module_state;
nothrow @nogc:

    Array!(PcapInterface*) interfaces;

    PcapInterface* findInterface(const(char)[] name)
    {
        foreach (PcapInterface* pcap; interfaces)
            if (pcap.name == name)
                return pcap;
        return null;
    }

    void init()
    {
        g_app.console.register_command!add("/tools/pcap", &this);
        static if (has!"tcp")
            g_app.console.register_collection!PCAPServer();
    }

    void update()
    {
        static if (has!"tcp")
            Collection!PCAPServer().update_all();
    }

    void post_update()
    {
        foreach (PcapInterface* pcap; interfaces)
            pcap.update();
    }

    import urt.meta.nullable;

    // /tools/pcap/add command
    void add(Session session, const(char)[] name, const(char)[] file)
    {
        if (name.empty)
        {
            session.write_line("PCAP interface must have a name");
            return;
        }
        foreach (PcapInterface* pcap; interfaces)
        {
            if (pcap.name == name)
            {
                session.write_line("PCAP interface '", name, "' already exists");
                return;
            }
        }
        String n = name.make_string();

        PcapInterface* pcap = alloc!PcapInterface();
        pcap.name = n.move;
        pcap.max_buffer_time = 100.msecs;

        if (!pcap.open_file(file))
        {
            log_info(ModuleName, "couldn't open PCAP file '", file, "'");
            free(pcap);
            return;
        }

        interfaces ~= pcap;

        log_info(ModuleName, "create PCAP interface '", name, "' to file: ", file);
    }
}


private:

struct SectionHeaderBlock
{
    uint type = 0x0A0D0D0A;
    uint blockLength = 0;
    uint byteOrderMagic = 0x1A2B3C4D;
    ushort majorVersion = 1;
    ushort minorVersion = 0;
    ulong sectionLength = -1;
}
static assert(SectionHeaderBlock.sizeof == 24);

struct InterfaceDescriptionBlock
{
    uint type = 0x00000001;
    uint blockLength = 0;
    ushort linkType;
    ushort reserved = 0;
    uint snapLength = 0;
}
static assert(InterfaceDescriptionBlock.sizeof == 16);

struct EnhancedPacketBlock
{
    uint type = 0x00000006;
    uint blockLength = 0;
    uint interfaceID;
    uint timestampHigh;
    uint timestampLow;
    uint capturedLength;
    uint originalLength;
}
static assert(EnhancedPacketBlock.sizeof == 28);

ubyte[T.sizeof] as_bytes(T)(auto ref const T data)
    => *cast(ubyte[T.sizeof]*)&data;

void write_option(ref Array!ubyte buffer, ushort option, const void[] data)
{
    buffer ~= option.as_bytes;
    buffer ~= (cast(ushort)data.length).as_bytes;
    buffer ~= cast(ubyte[])data;
    buffer.align_block();
}

void write_block_len(ref Array!ubyte buffer, size_t start_offset = 0)
{
    uint len = cast(uint)((buffer.length - start_offset) + 4);
    buffer ~= len.as_bytes;
    buffer[][start_offset + 4 .. start_offset + 8] = len.as_bytes; // TODO: what is wrong with array indexing?
    assert(buffer.length - start_offset == len);
}

void align_block(ref Array!ubyte buffer)
{
    buffer.resize(buffer.length.align_up!4);
}

version (fs)
{
    // Appends with one write in flight; once closed it drains its queue, closes the file and frees itself.
    struct LogFile
    {
    nothrow @nogc:
        @disable this(this);

        static LogFile* open(const(char)[] path, bool truncate, size_t queue_limit)
        {
            LogFile* log = alloc!LogFile();
            if (!log)
                return null;
            log._path = path.make_string();
            log._limit = queue_limit;
            log._request.callback = &advance;
            log._request.user_data = log;
            if (fs.open(log._request, log._file, log._path[], truncate ? fs.FileOpenMode.WriteTruncate : fs.FileOpenMode.Write, fs.FileOpenFlags.Sequential) != fs.Result.success)
            {
                log_warning("log", "couldn't open '", path, "'");
                free(log);
                return null;
            }
            return log;
        }

        // A record is kept or dropped whole; keep is for one that later records depend on.
        bool append(const(void)[] data, bool keep = false)
        {
            if (_step >= Step.close || (!keep && _queued.length + data.length > _limit))
            {
                _dropped += data.length;
                return false;
            }
            _queued ~= cast(const(ubyte)[])data;
            if (_step == Step.idle)
                pump();
            return true;
        }

        // length_at receives the bytes logged, as a ulong, at that offset from where the log began.
        void close(uint length_at = uint.max)
        {
            _length_at = length_at;
            _closing = true;
            if (_step == Step.idle)
                pump();
            else if (_step == Step.dead)
                release();
        }

    private:
        enum Step : ubyte { open, size, write, patch, idle, close, dead }

        fs.FileRequest _request;
        fs.File _file;
        Array!ubyte _queued;
        Array!ubyte _writing;
        String _path;
        ulong _origin;
        ulong _written;
        ulong _dropped;
        size_t _limit;
        uint _length_at;
        Step _step;
        bool _closing;

        void pump()
        {
            if (_queued.length)
            {
                swap(_queued, _writing);
                return submit(Step.write);
            }
            if (!_closing)
                _step = Step.idle;
            else
                submit(_length_at == uint.max ? Step.close : Step.patch);
        }

        void submit(Step next)
        {
            _step = next;
            fs.Result submitted;
            switch (next)
            {
                case Step.size:
                    submitted = fs.get_size(_request, _file, _origin);
                    break;
                case Step.write:
                    submitted = fs.write_at(_request, _file, _writing[], _origin + _written);
                    break;
                case Step.patch:
                    submitted = fs.write_at(_request, _file, (&_written)[0 .. 1], _origin + _length_at);
                    break;
                default:
                    submitted = fs.close(_request, _file);
                    break;
            }
            assert(submitted == fs.Result.success);
        }

        void fail()
        {
            log_warning("log", "'", _path, "' failed: ", _request.result);
            _dropped += _queued.length + _writing.length;
            _queued.clear();
            _writing.clear();
            if (_file.is_open())
                return submit(Step.close);
            _step = Step.dead;
            if (_closing)
                release();
        }

        void release()
        {
            if (_dropped)
                log_warning("log", "'", _path, "' dropped ", _dropped, " bytes");
            free(&this);
        }

        static void advance(ref fs.FileRequest request)
        {
            LogFile* log = cast(LogFile*)request.user_data;
            if (log._step != Step.close && (!request.result || (log._step == Step.write && !request.bytes)))
                return log.fail();
            final switch (log._step)
            {
                case Step.open:
                    return log.submit(Step.size);
                case Step.size:
                    return log.pump();
                case Step.write:
                    log._written += request.bytes;
                    log._writing.remove(0, request.bytes);
                    if (log._writing.length)
                        return log.submit(Step.write);
                    return log.pump();
                case Step.patch:
                    return log.submit(Step.close);
                case Step.close:
                    log._step = Step.dead;
                    if (log._closing)
                        log.release();
                    return;
                case Step.idle:
                case Step.dead:
                    assert(false);
            }
        }
    }
}

unittest
{
    version (fs)
    {
        import urt.file : create_directory, delete_file, load_file, remove_directory;
        import manager.fs : FileSystemModule, mount_filesystem, process_file_completions, unmount_filesystem;
        import driver.fs.host : host_backend;

        enum root = "stream_log_test.tmp";
        assert(create_directory(root));
        scope(exit) remove_directory(root);
        assert(mount_filesystem("log", host_backend(root)));
        scope(exit) unmount_filesystem("log");

        enum path = "log/data";
        LogFile* log = LogFile.open(path, true, 16);
        assert(log);
        assert(log.append("length..", true) && log.append("abcdefgh") && !log.append("x"));
        log.close(0);
        process_file_completions(() => !FileSystemModule.busy());

        void[] data = load_file("stream_log_test.tmp/data");
        assert(data.length == 16 && *cast(ulong*)data.ptr == 16 && (cast(const(char)[])data)[8 .. 16] == "abcdefgh");
        free(data);
        assert(delete_file("stream_log_test.tmp/data"));
    }
}
