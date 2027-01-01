module router.iface.address;

import urt.conv : format_uint, parse_uint;
import urt.driver.wpan : num_wpan;
import urt.inet : AddressFamily, InetAddress;
import urt.string.format : FormatArg;

import manager.features;

import router.iface.mac;

nothrow @nogc:


// A build with the module but no radio has no use for the addresses.
version (unittest)
    enum has_wpan = has!"wpan";
else
    enum has_wpan = has!"wpan" && num_wpan > 0;

enum ushort wpan_broadcast_pan = 0xFFFF;

struct WpanAddress
{
nothrow @nogc:

    EUI64 addr;     // a short address is its ul, as in WpanFrame
    ushort pan = wpan_broadcast_pan;
    bool extended;

    this(ushort pan, ushort address) pure
    {
        this.pan = pan;
        addr.ul = address;
    }

    this(ushort pan, EUI64 address) pure
    {
        this.pan = pan;
        addr = address;
        extended = true;
    }

    bool opEquals(ref const WpanAddress rhs) const pure
        => addr == rhs.addr && pan == rhs.pan && extended == rhs.extended;

    ptrdiff_t toString(char[] buffer, const(char)[], const(FormatArg)[]) const
    {
        const size_t offset = pan == wpan_broadcast_pan ? 5 : 10;
        const size_t length = offset + (extended ? EUI64.StringLen : 4);
        if (!buffer.ptr)
            return length;
        if (buffer.length < length)
            return -1;
        buffer[0 .. 5] = "wpan:";
        if (offset == 10)
        {
            pan.format_uint(buffer[5 .. 9], 16, 4, '0');
            buffer[9] = ':';
        }
        if (extended)
            addr.toString(buffer[offset .. length], null, null);
        else
            addr.ul.format_uint(buffer[offset .. length], 16, 4, '0');
        return length;
    }

    // wpan:[PAN:]address
    ptrdiff_t fromString(const(char)[] s)
    {
        if (s.length < 5 || s[0 .. 5] != "wpan:")
            return -1;
        size_t n, offset = 5;
        ushort pan = wpan_broadcast_pan;
        if (s.length > 9 && s[9] == ':')
        {
            pan = cast(ushort)s[5 .. 9].parse_uint(&n, 16);
            if (n != 4)
                return -1;
            offset = 10;
        }
        EUI64 eui;
        ptrdiff_t taken = eui.fromString(s[offset .. $]);
        if (taken > 0)
        {
            this = WpanAddress(pan, eui);
            return offset + taken;
        }
        ulong address = s[offset .. $].parse_uint(&n, 16);
        if (n != 4)
            return -1;
        this = WpanAddress(pan, cast(ushort)address);
        return offset + 4;
    }
}

enum NetFamily : byte
{
    unknown = AddressFamily.unknown,
    unspecified = AddressFamily.unspecified,
    unix = AddressFamily.unix,
    ipv4 = AddressFamily.ipv4,
    ipv6 = AddressFamily.ipv6,
    ether = AddressFamily.ether,
    link = AddressFamily.link,
    wpan = AddressFamily.max + 1,
}

struct NetAddress
{
nothrow @nogc:

    union
    {
        InetAddress inet;
        struct
        {
            NetFamily family;
            static if (has_wpan)
                WpanAddress wpan;
        }
    }

    this(InetAddress address) pure
    {
        inet = address;
    }

    static if (has_wpan)
    {
        this(WpanAddress address) pure
        {
            family = NetFamily.wpan;
            wpan = address;
        }

        inout(WpanAddress)* as_wpan() inout pure
            => family == NetFamily.wpan ? &wpan : null;
    }

    bool opEquals(ref const NetAddress rhs) const pure
    {
        static if (has_wpan)
        {
            if (family == NetFamily.wpan)
                return rhs.family == NetFamily.wpan && wpan == rhs.wpan;
        }
        else
            pragma(inline, true);
        return inet == rhs.inet;
    }

    // ignores the PAN, as it does a port or zone
    bool same_addr(ref const NetAddress rhs) const pure
    {
        static if (has_wpan)
        {
            if (family == NetFamily.wpan)
                return rhs.family == NetFamily.wpan && wpan.addr == rhs.wpan.addr && wpan.extended == rhs.wpan.extended;
        }
        else
            pragma(inline, true);
        return inet.same_addr(rhs.inet);
    }

    ptrdiff_t toString(char[] buffer, const(char)[] format, const(FormatArg)[] format_args) const
    {
        static if (has_wpan)
        {
            if (family == NetFamily.wpan)
                return wpan.toString(buffer, format, format_args);
        }
        else
            pragma(inline, true);
        return inet.toString(buffer, format, format_args);
    }

    ptrdiff_t fromString(const(char)[] s)
    {
        static if (has_wpan)
        {
            WpanAddress address;
            ptrdiff_t taken = address.fromString(s);
            if (taken > 0)
            {
                this = NetAddress(address);
                return taken;
            }
        }
        else
            pragma(inline, true);
        return inet.fromString(s);
    }
}
static assert(NetAddress.family.offsetof == InetAddress.family.offsetof && NetAddress.sizeof == InetAddress.sizeof);


unittest
{
    import urt.inet : IPAddr;

    char[33] buffer;
    {
        WpanAddress a;
        assert(a.fromString("wpan:0000") == 9 && a == WpanAddress(wpan_broadcast_pan, 0));
        assert(a.fromString("wpan:ABCD:001f") == 14 && a == WpanAddress(0xABCD, 0x1F));
        EUI64 eui = EUI64(0x02, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77);
        assert(a.fromString("wpan:02:11:22:33:44:55:66:77") == 28 && a == WpanAddress(wpan_broadcast_pan, eui));
        assert(a.fromString("wpan:1234:0211223344556677") == 26 && a == WpanAddress(0x1234, eui));
        EUI64 two;
        two.ul = 2;
        assert(WpanAddress(0x1234, 2) != WpanAddress(0x1234, two));
        foreach (text; ["", "wpan:", "0002", "wpan:123", "wpan:00021", "wpan:xxxx:0001", "wpan:1234:001", "wpan:1234:000100"])
            assert(a.fromString(text) == -1);
        foreach (text; ["wpan:0000", "wpan:ABCD:001F", "wpan:02:11:22:33:44:55:66:77", "wpan:1234:02:11:22:33:44:55:66:77"])
        {
            assert(a.fromString(text) == text.length);
            assert(a.toString(null, null, null) == text.length);
            assert(a.toString(buffer[0 .. text.length - 1], null, null) == -1);
            assert(buffer[0 .. a.toString(buffer, null, null)] == text);
        }
    }
    {
        NetAddress a = NetAddress(InetAddress(IPAddr(192, 0, 2, 1), 80));
        NetAddress b = NetAddress(InetAddress(IPAddr(192, 0, 2, 2), 80));
        assert(a.family == NetFamily.ipv4 && a == a && a != b);
        assert(b.fromString("192.0.2.1:80") == 12 && b == a);
        assert(buffer[0 .. b.toString(buffer, null, null)] == "192.0.2.1:80");
        assert(b.fromString("wpan:") == -1);
        static if (has_wpan)
        {
            NetAddress c = NetAddress(WpanAddress(0x1234, 2));
            NetAddress d = NetAddress(WpanAddress(0x1235, 2));
            assert(c.as_wpan && !a.as_wpan);
            assert(c == c && c != d && c != a && a != c);
            assert(c.same_addr(d) && !c.same_addr(a) && !a.same_addr(c));
            assert(b.fromString("wpan:1234:0002") == 14 && b == c);
            assert(buffer[0 .. b.toString(buffer, null, null)] == "wpan:1234:0002");
        }
    }
}
