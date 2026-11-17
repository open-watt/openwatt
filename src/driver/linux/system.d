module driver.linux.system;

version (linux):

import urt.driver.ota : ota_activation_unknown;
import urt.endian : LittleEndian;
import urt.file : sync_directory;
import urt.internal.stdc.errno : errno, ENOENT;
import urt.internal.sys.posix : open, close, read, write, fsync, unlink, readlink, pread, ssize_t, mode_t, time_t, tm, O_RDONLY, O_WRONLY, O_RDWR, O_CREAT, O_TRUNC;
import urt.log;
import urt.string.format : tconcat;
import urt.time : Duration, MonoTime, getTime, msecs, seconds;

import driver.system : ResetClass;

nothrow @nogc:


enum mode_t mode_0755 = 0x1ED;
enum int exit_restart = 42; // child exit code that asks the supervisor to relaunch

const(char)[] install_dir()
{
    if (g_dir_len == 0)
    {
        ssize_t n = readlink("/proc/self/exe", g_dir.ptr, g_dir.length);
        if (n <= 0)
            return null;
        size_t end = cast(size_t)n;
        while (end > 0 && g_dir[end - 1] != '/')
            --end;
        g_dir_len = end;
    }
    return g_dir[0 .. g_dir_len];
}

int current_slot()
{
    char* s = getenv("OW_SLOT");
    return s ? atoi(s) : -1;
}

void system_reboot()
{
    g_reboot = true;
}

// computers carry a software identity (persisted node.id): a Pi's identity travels
// with its SD card, not the board
ulong unique_device_id() => 0;

bool reboot_pending() => g_reboot;

// The supervisor tells a relaunched process how its predecessor ended.
const(char)[] reset_reason()
{
    const(char)* v = getenv("OW_LAST_END");
    return v ? v[0 .. cstrlen(v)] : null;
}

Duration os_timezone_offset()
{
    tzset();
    time_t now = time(null);
    tm local;
    if (!localtime_r(&now, &local))
        return Duration.zero;
    return local.tm_gmtoff.seconds;
}

ResetClass reset_class()
{
    switch (reset_reason())
    {
        case "crashed": return ResetClass.crash;
        case "stopped": return ResetClass.deliberate;
        case "started": return ResetClass.deliberate;
        default:        return ResetClass.unknown;
    }
}

bool ota_supported() => true;

size_t ota_partition_size() => 256 * 1024 * 1024;

int ota_begin(size_t image_size, ref uint handle)
{
    return begin_slot(current_slot(), handle);
}

int ota_write(uint handle, const(ubyte)[] data)
{
    if (g_ota_fd < 0)
        return -1;
    size_t off = 0;
    while (off < data.length)
    {
        ssize_t n = write(g_ota_fd, data.ptr + off, data.length - off);
        if (n <= 0)
            return -1;
        off += n;
    }
    return 0;
}

int ota_end(uint handle)
{
    if (g_ota_fd < 0)
        return -1;
    if (!validate_elf(g_ota_fd))
    {
        log_error("ota", "uploaded image is not a compatible Linux ELF executable");
        ota_abort(handle);
        return -1;
    }
    bool ok = fsync(g_ota_fd) == 0;
    ok = close(g_ota_fd) == 0 && ok;
    g_ota_fd = -1;

    char[4096] final_buf = void;
    const(char)* final_path = zpath(final_buf, tconcat("openwatt.", g_ota_slot));
    // Settle any earlier uncertain marker change before reusing a slot name.
    if (!ok || !final_path || !sync_install() || rename(g_ota_part.ptr, final_path) != 0 || !sync_install())
    {
        unlink(g_ota_part.ptr);
        log_error("ota", "persist slot ", g_ota_slot, " failed");
        return -1;
    }

    int result = write_next(g_ota_slot);
    if (result == ota_activation_unknown)
    {
        // The rename was visible. A plain failure is safe only after durable restoration.
        if (write_next(g_ota_previous) != 0)
            return ota_activation_unknown;
        return -1;
    }
    if (result != 0)
        return result;
    log_notice("ota", "staged slot ", g_ota_slot, "; restart to apply");
    return 0;
}

void ota_abort(uint handle)
{
    if (g_ota_fd >= 0)
    {
        close(g_ota_fd);
        g_ota_fd = -1;
        unlink(g_ota_part.ptr);
    }
}

void ignore_sigpipe()
{
    signal(SIGPIPE, cast(void*)1); // SIG_IGN
}

void supervisor_attach()
{
    char* s = getenv("OW_WATCHDOG_FD");
    if (!s)
        return;
    g_watchdog_fd = atoi(s);
}

void supervisor_heartbeat()
{
    if (g_watchdog_fd < 0)
        return;
    MonoTime now = getTime();
    if (g_last_feed != MonoTime.init && now - g_last_feed < msecs(500))
        return;
    g_last_feed = now;
    watchdog_write("h\n");
}

// Slot probation is the supervisor's: it soaks and rolls back on its own count.
void ota_push_policy(uint commit_secs, uint watchdog_ms, uint max_fail)
{
    watchdog_write(tconcat("cfg commit=", commit_secs, " watchdog=", watchdog_ms, " maxfail=", max_fail, "\n"));
}


package bool read_next(out int slot, bool* malformed = null)
{
    char[4096] pb = void;
    const(char)* p = zpath(pb, "openwatt.next");
    if (!p)
        return false;
    int fd = open(p, O_RDONLY, 0);
    if (fd < 0)
        return errno == ENOENT;
    char[64] buf = void;
    size_t n;
    while (n < buf.length)
    {
        ssize_t count = read(fd, buf.ptr + n, buf.length - n);
        if (count < 0)
        {
            close(fd);
            return false;
        }
        if (!count)
            break;
        n += count;
    }
    if (close(fd) != 0)
        return false;
    const(char)[] text = buf[0 .. n];
    if (n < buf.length && take_number(text, "", slot) && slot > 0 && !text.length)
        return true;
    if (malformed)
        *malformed = true;
    return false;
}

package bool take_number(ref const(char)[] text, string key, out int value)
{
    if (text.length < key.length + 2 || text[0 .. key.length] != key)
        return false;
    foreach (i, c; text[key.length .. $])
    {
        if (c == '\n' && i)
        {
            text = text[key.length + i + 1 .. $];
            return true;
        }
        if (c < '0' || c > '9' || value > (int.max - (c - '0')) / 10)
            return false;
        value = value * 10 + (c - '0');
    }
    return false;
}

package int write_next(int slot)
{
    if (slot)
        return write_slot_file("openwatt.next", tconcat(slot, '\n'));
    return remove_slot_file("openwatt.next");
}

package int remove_slot_file(string name)
{
    char[4096] pb = void;
    const(char)* p = zpath(pb, name);
    if (!p || (unlink(p) != 0 && errno != ENOENT))
        return -1;
    return sync_install() ? 0 : ota_activation_unknown;
}

package int write_slot_file(string name, const(char)[] txt)
{
    char[4096] tb = void, pb = void;
    const(char)* tmp = zpath(tb, tconcat(name, ".tmp"));
    const(char)* dst = zpath(pb, name);
    if (!tmp || !dst)
        return -1;
    version (unittest)
    {
        bool fail = (write_faults & 1) != 0;
        write_faults >>= 1;
        if (fail)
            return -1;
    }
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, mode_0755);
    if (fd < 0)
        return -1;
    bool ok = write(fd, txt.ptr, txt.length) == txt.length && fsync(fd) == 0;
    ok = close(fd) == 0 && ok;
    if (!ok || rename(tmp, dst) != 0)
    {
        unlink(tmp);
        return -1;
    }
    return sync_install() ? 0 : ota_activation_unknown;
}


private:

enum int SIGPIPE = 13;

__gshared char[4096] g_dir;
__gshared size_t g_dir_len; // length incl. trailing '/'; 0 until resolved
__gshared int g_ota_fd = -1;
__gshared int g_ota_slot;
__gshared int g_ota_previous;
__gshared char[4096] g_ota_part; // null-terminated ".part" path of the in-progress write
__gshared int g_watchdog_fd = -1;
__gshared MonoTime g_last_feed;
__gshared bool g_reboot;

extern(C) nothrow @nogc
{
    void* signal(int signum, void* handler);
    char* getenv(scope const(char)* name);
    int chmod(scope const(char)* path, mode_t mode);
    int rename(scope const(char)* oldp, scope const(char)* newp);
    int atoi(scope const(char)* s);
    time_t time(time_t* t);
    void tzset();
    tm* localtime_r(scope const time_t* timep, tm* result);
}

int begin_slot(int slot, ref uint handle)
{
    if (g_ota_fd >= 0 || !install_dir().length)
        return -1;

    // During probation the running, known-good and pending images can all differ.
    import driver.linux.supervisor : read_state;
    int good, fail;
    if (!read_state(good, fail))
        return -1;
    if (slot < good)
        slot = good;
    if (slot < 1)
        slot = 1; // reserved for bootstrap
    if (slot >= int.max - 1 || !read_next(g_ota_previous))
        return -1;
    g_ota_slot = slot + 1;
    if (g_ota_slot == g_ota_previous)
        ++g_ota_slot;

    const(char)* part = zpath(g_ota_part, tconcat("openwatt.", g_ota_slot, ".part"));
    if (!part)
        return -1;
    g_ota_fd = open(part, O_RDWR | O_CREAT | O_TRUNC, mode_0755);
    if (g_ota_fd < 0)
    {
        log_error("ota", "open ", g_ota_part.ptr[0 .. cstrlen(g_ota_part.ptr)], " failed");
        return -1;
    }
    handle = cast(uint)(g_ota_slot);
    return 0;
}

void watchdog_write(const(char)[] s)
{
    if (g_watchdog_fd >= 0)
        write(g_watchdog_fd, s.ptr, s.length);
}

size_t cstrlen(const(char)* s)
{
    size_t n = 0;
    while (s[n])
        ++n;
    return n;
}

const(char)* zpath(char[] buf, const(char)[] name)
{
    const(char)[] dir = install_dir();
    if (dir.length + name.length + 1 > buf.length)
        return null;
    buf[0 .. dir.length] = dir[];
    buf[dir.length .. dir.length + name.length] = name[];
    buf[dir.length + name.length] = '\0';
    return buf.ptr;
}

bool sync_install()
{
    version (unittest)
    {
        bool fail = (sync_faults & 1) != 0;
        sync_faults >>= 1;
        if (fail)
            return false;
    }
    return sync_directory(install_dir()).succeeded;
}

bool validate_elf(int fd)
{
    enum ubyte elf_class_32 = 1;
    enum ubyte elf_class_64 = 2;
    enum ubyte elf_data_lsb = 1;
    enum ubyte elf_data_msb = 2;
    enum ushort et_exec = 2;
    enum ushort et_dyn = 3;

    ubyte[64] hdr = void;
    ssize_t n = pread(fd, hdr.ptr, hdr.length, 0);
    if (n < 24)
        return false;
    if (hdr[0] != 0x7f || hdr[1] != 'E' || hdr[2] != 'L' || hdr[3] != 'F')
        return false;

    ubyte expected_class = size_t.sizeof == 8 ? elf_class_64 : elf_class_32;
    if (hdr[4] != expected_class)
        return false;

    ubyte expected_data = LittleEndian ? elf_data_lsb : elf_data_msb;
    if (hdr[5] != expected_data || hdr[6] != 1)
        return false;

    ushort type = elf_u16(hdr, 16);
    if (type != et_exec && type != et_dyn)
        return false;

    return elf_u16(hdr, 18) == expected_elf_machine;
}

ushort elf_u16(ref const ubyte[64] hdr, size_t off)
{
    if (hdr[5] == 1)
        return cast(ushort)(hdr[off] | (hdr[off + 1] << 8));
    return cast(ushort)((hdr[off] << 8) | hdr[off + 1]);
}

ushort expected_elf_machine()
{
    version (X86)        return 3;   // EM_386
    else version (X86_64) return 62;  // EM_X86_64
    else version (ARM)    return 40;  // EM_ARM
    else version (AArch64) return 183; // EM_AARCH64
    else version (RISCV32) return 243; // EM_RISCV
    else version (RISCV64) return 243; // EM_RISCV
    else static assert(false, "Linux OTA ELF validation does not know this architecture");
}


version (unittest)
{
    import urt.internal.sys.posix : mkdir, rmdir;

    extern(C) char* mkdtemp(char* path);
    package __gshared uint sync_faults, write_faults;

    package void with_test_install(scope void delegate() nothrow @nogc test)
    {
        char[4096] saved = g_dir;
        auto len = g_dir_len;
        enum temp = "./openwatt-ota-XXXXXX";
        g_dir[0 .. temp.length + 1] = temp ~ "\0";
        assert(mkdtemp(g_dir.ptr));
        g_dir[temp.length] = '/';
        g_dir_len = temp.length + 1;
        scope(exit)
        {
            char[4096] buf = void;
            static foreach (name; ["openwatt.next", "openwatt.state", "openwatt.rollback", "openwatt.2", "openwatt.3"])
                unlink(zpath(buf, name));
            g_dir[temp.length] = 0;
            assert(rmdir(g_dir.ptr) == 0);
            g_dir = saved;
            g_dir_len = len;
            sync_faults = write_faults = 0;
        }
        test();
    }
}

unittest
{
    with_test_install({
        uint handle, other;
        int pending;
        assert(write_slot_file("openwatt.state", "good=2\nfail=0\n") == 0);
        assert(begin_slot(1, handle) == 0 && handle == 3);
        ota_abort(handle);
        assert(write_slot_file("openwatt.state", "good=1\nfail=0\n") == 0);
        assert(write_slot_file("openwatt.2", "old") == 0);
        assert(write_next(2) == 0);
        assert(begin_slot(1, handle) == 0 && handle == 3);
        assert(begin_slot(1, other) != 0);
        ota_abort(handle);
        assert(read_next(pending) && pending == 2);

        assert(begin_slot(1, handle) == 0);
        assert(ota_end(handle) == -1);
        assert(read_next(pending) && pending == 2);

        ubyte[64] header = void;
        int fd = open("/proc/self/exe", O_RDONLY, 0);
        assert(fd >= 0 && read(fd, header.ptr, header.length) == header.length);
        close(fd);

        assert(begin_slot(1, handle) == 0);
        close(g_ota_fd);
        g_ota_fd = open(g_ota_part.ptr, O_RDONLY, 0);
        assert(g_ota_fd >= 0 && ota_write(handle, header) == -1);
        ota_abort(handle);
        assert(read_next(pending) && pending == 2);

        // Directory barriers before reuse, after slot rename, after marker rename and on restoration.
        static foreach (faults; [1u, 2u, 4u, 12u])
        {
            assert(begin_slot(1, handle) == 0 && handle == 3);
            assert(ota_write(handle, header) == 0);
            sync_faults = faults;
            assert(ota_end(handle) == (faults == 12 ? ota_activation_unknown : -1));
            assert(!sync_faults && read_next(pending) && pending == 2);
        }
        char[4096] buf = void;
        fd = open(zpath(buf, "openwatt.2"), O_RDONLY, 0);
        char[4] old;
        assert(fd >= 0 && read(fd, old.ptr, old.length) == 3 && old[0 .. 3] == "old");
        close(fd);

        const(char)* tmp = zpath(buf, "openwatt.next.tmp");
        assert(mkdir(tmp, mode_0755) == 0);
        assert(begin_slot(1, handle) == 0 && ota_write(handle, header) == 0);
        assert(ota_end(handle) == -1 && read_next(pending) && pending == 2);
        assert(rmdir(tmp) == 0);
        assert(begin_slot(1, handle) == 0 && ota_write(handle, header) == 0);
        assert(ota_end(handle) == 0 && read_next(pending) && pending == 3);

        assert(write_next(0) == 0);
        assert(begin_slot(1, handle) == 0 && ota_write(handle, header) == 0);
        sync_faults = 4;
        assert(ota_end(handle) == -1 && read_next(pending) && !pending);
        assert(write_slot_file("openwatt.next", "2") == 0);
        assert(begin_slot(1, handle) != 0);
    });
}
