module driver.fs.tuya_uf;

version (fs_tuya_uf):

import urt.driver.bk7231.alloc : sdk_free = free, sdk_malloc = malloc;
import urt.driver.flash : FlashPartition;
import driver.flash : FlashRegion, platform_flash_region;
import urt.log : log_warning;
import urt.mem : alloc, free;

import driver.fs : FileBackend, StorageBackend;

nothrow @nogc:


FileBackend tuya_uf_backend()
    => FileBackend(null, &StorageBackend!TuyaUf.ops);


private:

struct TuyaUf
{
static nothrow @nogc:
    enum flat = true;

    bool stat(const(char)[] path, out ulong size)
    {
        char[name_capacity] name = void;
        uint length;
        if (!copy_name(path, name[]) || !mount() || uf_get_size(_volume, name.ptr, &length) != 0)
            return false;
        size = length;
        return true;
    }

    bool remove(const(char)[] path)
    {
        char[name_capacity] name = void;
        return copy_name(path, name[]) && mount() && uf_delete(_volume, name.ptr) == 0;
    }

    bool mkdir(const(char)[] path)
        => mount();

    int open(const(char)[] path, bool write, bool truncate)
    {
        char[name_capacity] name = void;
        if (!copy_name(path, name[]) || !mount())
            return -1;
        auto mode = Mode.read;
        if (write)
        {
            uint length;
            mode = !truncate && uf_get_size(_volume, name.ptr, &length) == 0 ? Mode.update : Mode.create;
        }
        Handle* file;
        return uf_open(_volume, name.ptr, mode, &file) == 0 ? descriptor(file) : -1;
    }

    ptrdiff_t read(int fd, void[] buffer)
    {
        if (!buffer.length)
            return 0;
        uint length;
        return uf_read(_volume, handle(fd), buffer.ptr, cast(uint)buffer.length, &length) == 0 ? length : -1;
    }

    ptrdiff_t write(int fd, const(void)[] data)
    {
        if (!data.length)
            return 0;
        uint length;
        return uf_write(_volume, handle(fd), data.ptr, cast(uint)data.length, &length) == 0 ? length : -1;
    }

    bool close(int fd)
    {
        auto file = handle(fd);
        uf_close(&file);
        return true;
    }

    ulong size(int fd)
        => handle(fd).entry.size;

    long seek(int fd, long offset, int whence)
    {
        auto file = handle(fd);
        if (whence == 1)
            offset += file.position;
        else if (whence == 2)
            offset += file.entry.size;
        if (offset < 0 || offset > file.entry.size)
            return -1;
        file.position = cast(uint)offset;
        return offset;
    }

    bool set_size(int fd, ulong length)
        => size(fd) == length;

    // UF commits every mutation through synchronous flash callbacks.
    bool sync(int fd)
        => true;

    int scan_open()
    {
        if (!mount())
            return -1;
        auto snapshot = cast(DirectorySnapshot*)alloc(DirectorySnapshot.sizeof).ptr;
        if (!snapshot)
            return -1;
        snapshot.next = 0;
        if (!read_directory(0, snapshot.directory))
        {
            free(snapshot);
            return -1;
        }
        foreach (ref entry; snapshot.directory.entries[0 .. snapshot.directory.count])
        {
            if (!entry.name[0])
            {
                free(snapshot);
                return -1;
            }
        }
        return descriptor(snapshot);
    }

    ptrdiff_t scan_read(int fd, char[] buffer, out ulong size)
    {
        auto snapshot = cast(DirectorySnapshot*)cast(size_t)fd;
        if (snapshot.next == snapshot.directory.count)
            return 0;
        auto entry = &snapshot.directory.entries[snapshot.next++];
        size_t length;
        while (length < entry.name.length && entry.name[length])
            ++length;
        if (!length || length > buffer.length)
            return -1;
        buffer[0 .. length] = entry.name[0 .. length];
        size = entry.size;
        return length;
    }

    void scan_close(int fd)
        => free(cast(DirectorySnapshot*)cast(size_t)fd);
}

enum uint sector_size = 4096;
enum name_capacity = 32;
enum directory_magic = 0x98764321;
enum Mode : ubyte { create = 1, read = 2, update = 3 }

// Tuya's BK7231N platform 0.0.28 storage adapter describes a single 96 KiB volume.
__gshared FlashPartition _partition = { address: 0x1D2000, size: 0x18000, erase_size: sector_size, program_size: 1 };

// ABI of the UF core shipped in the Tuya BK7231N SDK.
struct Entry
{
    char[name_capacity] name;
    uint size;
    ushort[32] sectors;
}

struct Handle
{
    Mode mode;
    uint position;
    Entry entry;
}

struct Directory
{
    uint magic, checksum, revision;
    ushort sector, count;
    Entry[40] entries;
    ubyte[80] padding;
}

struct DirectorySnapshot
{
    uint next;
    Directory directory;
}

alias ReadFlash = extern(C) int function(uint, void*, uint) nothrow @nogc;
alias WriteFlash = extern(C) int function(uint, const(void)*, uint) nothrow @nogc;
alias EraseFlash = extern(C) int function(uint, uint) nothrow @nogc;
alias Checksum = extern(C) uint function(const(void)*, uint) nothrow @nogc;

struct Range { uint start, length; }
struct Geometry
{
    uint sector_bytes;
    ReadFlash read;
    WriteFlash write;
    EraseFlash erase;
    Checksum checksum;
    ushort ranges;
    Range[3] extents;
}

static assert(Directory.sizeof == sector_size && Handle.sizeof == 108 && Geometry.sizeof == 48);

__gshared void* _volume;
__gshared FlashRegion _region;

bool mount()
{
    if (_volume)
        return true;
    auto directory = cast(Directory*)alloc(Directory.sizeof).ptr;
    if (!directory)
        return false;
    _region = platform_flash_region(_partition);
    // UF initialises an unknown volume, so only recognised metadata is mounted.
    bool recognised = read_directory(0, *directory) || read_directory(sector_size, *directory);
    free(directory);
    if (!recognised)
        return false;
    const Geometry geometry = {
        _region.erase_size, &ow_uf_read_flash, &ow_uf_write_flash, &ow_uf_erase_flash, null, 1,
        [Range(_partition.address, _region.size), Range.init, Range.init]
    };
    return uf_init(&_volume, &geometry) == 0;
}

bool read_directory(uint offset, ref Directory directory)
{
    auto bytes = (cast(ubyte*)&directory)[0 .. Directory.sizeof];
    if (!_region.read(offset, bytes) || directory.magic != directory_magic || directory.count > directory.entries.length)
        return false;
    uint checksum;
    foreach (b; bytes[8 .. $])
        checksum += b;
    return checksum == directory.checksum;
}

bool copy_name(const(char)[] path, char[] name)
{
    if (!path.length || path.length >= name.length)
        return false;
    foreach (ch; path)
        if (ch == '\0')
            return false;
    name[0 .. path.length] = path[];
    name[path.length] = '\0';
    return true;
}

int descriptor(void* p)
    => cast(int)cast(size_t)p;

Handle* handle(int fd)
    => cast(Handle*)cast(size_t)fd;

extern(C) int ow_uf_read_flash(uint address, void* buffer, uint length)
    => _region.read(address - _partition.address, (cast(ubyte*)buffer)[0 .. length]) ? 0 : -1;

extern(C) int ow_uf_write_flash(uint address, const(void)* buffer, uint length)
    => _region.program(address - _partition.address, (cast(const(ubyte)*)buffer)[0 .. length]) ? 0 : -1;

extern(C) int ow_uf_erase_flash(uint address, uint length)
    => length == sector_size && _region.erase(address - _partition.address, length) ? 0 : -1;

extern(C)
{
    int uf_init(void** volume, const(Geometry)* geometry);
    int uf_open(void* volume, const(char)* name, Mode mode, Handle** file);
    void uf_close(Handle** file);
    int uf_read(void* volume, Handle* file, void* buffer, uint length, uint* transferred);
    int uf_write(void* volume, Handle* file, const(void)* buffer, uint length, uint* transferred);
    int uf_get_size(void* volume, const(char)* name, uint* size);
    int uf_delete(void* volume, const(char)* name);

    void* Malloc(uint bytes)
        => sdk_malloc(bytes);

    void Free(void* p)
        => sdk_free(p);

    // tuya_uf_glue.c forwards UF's PrintErrLog here.
    void ow_uf_log(const(char)* message, size_t length)
        => log_warning("uf", message[0 .. length]);
}
