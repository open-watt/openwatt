module driver.boards.hap_ax2_identity;

version (HapAx2):

import urt.endian : littleEndianToNative;
import urt.hash : fnv1a64;

nothrow @nogc:

ulong board_unique_id()
{
    auto serial = hard_config_tag(0x0b);
    size_t length;
    foreach (byte_; serial)
    {
        if (!byte_)
            break;
        if (length == 32 || !(byte_ >= '0' && byte_ <= '9' || byte_ >= 'A' && byte_ <= 'Z' || byte_ >= 'a' && byte_ <= 'z' || byte_ == '-'))
            return 0;
        ++length;
    }
    if (!length)
        return 0;
    immutable id = fnv1a64(serial[0 .. length]);
    return id ? id : 1;
}

bool board_base_mac(ref ubyte[6] address)
{
    const mac = hard_config_tag(4);
    if (mac.length < address.length || (mac[0] & 1) || mac[0 .. address.length] == ubyte[6].init[])
        return false;
    address[] = mac[0 .. address.length];
    return true;
}

private:

struct RouterBootHardConfig
{
    size_t address;
    size_t size;
}

extern(C) extern __gshared const RouterBootHardConfig routerboot_hard_config;

const(ubyte)[] hard_config_tag(ushort tag)
{
    enum hard_magic = 0x64726148;
    if (!routerboot_hard_config.size)
        return null;
    auto data = (cast(const ubyte*)routerboot_hard_config.address)[0 .. routerboot_hard_config.size];
    if (littleEndianToNative!uint(data[0 .. 4]) != hard_magic)
        return null;
    data = data[4 .. $];

    while (data.length >= 4)
    {
        immutable header = littleEndianToNative!uint(data[0 .. 4]);
        immutable id = cast(ushort)header;
        immutable length = header >> 16;
        data = data[4 .. $];
        if (!id || header == uint.max || length > data.length)
            return null;
        if (id == tag)
            return data[0 .. length];
        data = data[length .. $];
    }
    return null;
}
