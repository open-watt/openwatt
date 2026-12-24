module driver.ota_routerboot;

version (fs_yaffs):

import urt.digest.sha : SHA256Context, sha_finalise, sha_init, sha_update;
import urt.driver.ota : ImageId, ota_activation_unknown;
import urt.encoding : hex_decode;
import urt.endian : littleEndianToNative;
import urt.fibre : Fibre, yield;
import urt.lifetime : emplace;
import urt.log : log_error, log_notice;
import urt.mem : alloc, free;
import urt.string : String, contains, make_string;
import urt.time : MonoTime, get_time, msecs, seconds;
import urt.util : min;

import driver.boards.routerboot : BootDevice, access_boot_device, boot_settings_busy;
import driver.fs : queue_flash_work;
import driver.system : OtaComplete, system_reboot;

import manager : EventPriority, g_app, register_doorbell, ring;
import fs = manager.fs;
import manager.console.session : Session;

nothrow @nogc:

enum has_ota = true;

bool ota_supported()
{
    enum needed = fs.FileCaps.atomic_replace | fs.FileCaps.hard_link | fs.FileCaps.namespace_sync;
    return (fs.file_caps(root) & needed) == needed;
}

size_t ota_partition_size() => 4 * 1024 * 1024;
bool ota_flash_busy() => _work != Work.idle || _installed;

void arm_firmware_update(Session session, const(char)[] sha256)
{
    ImageId digest;
    if (ota_flash_busy() || _upload.length || sha256.length != 64 ||
        hex_decode(sha256, digest[]) != digest.length)
    {
        session.write_line("Update requires a SHA-256 digest and an idle updater");
        return;
    }
    _digest = digest;
    _armed = true;
    session.write_line("Armed for one HTTP upload");
}

int ota_begin(size_t size, ref uint handle)
{
    handle = 0;
    if (!_armed || ota_flash_busy() || _upload.length || !ota_supported() || !allocate_upload(size))
        return -1;
    _armed = false;
    handle = 1;
    return 0;
}

int ota_write(uint handle, const(ubyte)[] bytes)
{
    if (handle != 1 || ota_flash_busy() || bytes.length > _upload.length - _received)
        return -1;
    _upload[_received .. _received + bytes.length] = bytes[];
    _received += bytes.length;
    return 0;
}

void ota_finish(uint handle, OtaComplete complete)
{
    if (handle == 1 && start(Work.upload))
    {
        _complete = complete;
        return;
    }
    ota_abort(handle);
    complete(-1);
}

void ota_abort(uint handle)
{
    if (handle == 1 && !ota_flash_busy())
        clear_upload();
}

void update_firmware(Session session, const(char)[] path)
{
    if (!path.length || path.length > 1023 || !start(Work.file))
    {
        session.write_line("Cannot queue firmware update");
        return;
    }
    _input = path.make_string();
    session.write_line("Update queued. The device will reboot after a successful install.");
}

void restore_firmware(Session session, const(char)[] revision)
{
    if (revision.length && revision != "previous" && revision != "routeros")
        session.write_line("Select revision=previous or revision=routeros");
    else if (!start(revision == "routeros" ? Work.factory : Work.previous))
        session.write_line("Cannot queue firmware restore");
    else
        session.write_line("Restore queued. Check the log before rebooting.");
}

private:

version (HapAx2)
{
    enum root = "/boot";
    enum active = root ~ "/kernel";
}
else
{
    enum root = "/flash";
    enum active = root ~ "/bootimage";
}
enum stage = active ~ ".next";
enum previous = active ~ ".previous";
enum factory = active ~ ".original";
enum saved = active ~ ".keep";
enum selected = active ~ ".restore";

enum Work : ubyte { idle, upload, file, previous, factory }
enum Image : ubyte { missing, invalid, openwatt, routeros }

__gshared Work _work;
__gshared Fibre* _worker;
__gshared MonoTime _deadline;
__gshared ubyte _doorbell = ubyte.max;
__gshared bool _waiting, _armed, _installed;
__gshared ImageId _digest;
__gshared OtaComplete _complete;
__gshared String _input;
__gshared ubyte[] _upload;
__gshared size_t _received;
__gshared int _result;

bool start(Work work)
{
    if (ota_flash_busy() || boot_settings_busy() || !ota_supported() || (_upload.length != 0) != (work == Work.upload))
        return false;
    if (!_worker)
    {
        auto memory = alloc(Fibre.sizeof, Fibre.alignof);
        if (!memory.length)
            return false;
        _worker = emplace(cast(Fibre*)memory.ptr, size_t(32 * 1024));
        _doorbell = register_doorbell(&step, EventPriority.bulk);
    }
    _work = work;
    _worker.recycle(&run, null);
    ring(_doorbell);
    return true;
}

void step(MonoTime)
{
    if (_waiting || _work == Work.idle)
        return;
    _deadline = get_time() + 2.msecs;
    _worker.resume();
    if (!_worker.is_finished())
    {
        if (!_waiting)
            ring(_doorbell);
        return;
    }

    const work = _work;
    _work = Work.idle;
    const install = work == Work.upload || work == Work.file;
    // Nothing more is admitted between an install and the reboot that starts it.
    _installed = install && _result == 0;
    if (work == Work.upload)
        _complete(_result);
    else if (_result == ota_activation_unknown)
        log_error("ota", "activation could not be confirmed; the selected image may boot on restart");
    else if (_result != 0)
        log_error("ota", install ? "update failed" : "restore failed");
    else if (install)
    {
        log_notice("ota", "update installed; rebooting");
        g_app.schedule(get_time() + 1.seconds, (MonoTime) { system_reboot(); });
    }
    else
        log_notice("ota", "restore selected; reboot to apply");
}

void run(void*)
{
    _result = -1;
    if (recover_previous())
    {
        if (_work == Work.previous || _work == Work.factory)
            _result = restore(_work == Work.factory);
        else if (_work == Work.upload ? digest_matches() : load_upload())
            _result = install();
    }
    _input = null;
    clear_upload();
}

bool allocate_upload(ulong size)
{
    if (size > ota_partition_size())
        return false;
    _upload = cast(ubyte[])alloc(cast(size_t)size);
    _received = 0;
    return _upload.length != 0;
}

void clear_upload()
{
    free(_upload);
    _upload = null;
    _received = 0;
}

bool load_upload()
{
    Source input;
    return input.open(_input[]) && allocate_upload(input.size) && transfer!(fs.read)(input.file, _upload);
}

bool digest_matches()
{
    if (_received != _upload.length)
        return false;
    SHA256Context hash;
    sha_init(hash);
    for (const(ubyte)[] left = _upload; left.length;)
    {
        if (get_time() >= _deadline)
            yield();
        const count = min(left.length, 4096);
        sha_update(hash, left[0 .. count]);
        left = left[count .. $];
    }
    return sha_finalise(hash) == _digest;
}

int install()
{
    auto image = Source(_upload);
    auto current = image_kind(active);
    if (classify(image) != Image.openwatt || current == Image.invalid || !remove(stage) ||
        !set_boot_mode(BootDevice.flash_then_ethernet) || !protect_factory(current))
        return -1;

    bool replace_active;
    if (!make_room(_upload.length, current, replace_active))
        return -1;
    if (replace_active)
    {
        if (!link(factory, stage))
            return -1;
        const result = publish(stage);
        if (result != 0)
            return result;
        log_notice("ota", "factory RouterOS selected until the replacement is verified");
    }
    ulong free;
    if (!free_space(free) || _upload.length > free || !write_file(stage, _upload) || !holds(stage, image))
    {
        remove(stage);
        log_error("ota", "could not write the new image", replace_active ? "; the board will boot factory RouterOS" : "");
        return -1;
    }
    return activate(stage, current == Image.openwatt && !replace_active);
}

// YAFFS keeps a file's data under one of its names, and replacing that name can lose the others if power fails.
// The factory name must therefore hold the data, with the boot name as a link that can be replaced safely.
bool protect_factory(ref Image current)
{
    const kept = image_kind(factory);
    if (kept == Image.routeros)
    {
        if (current == Image.missing)
        {
            // Power failed after the rename below, before the link.
            current = Image.routeros;
            return link(factory, active) && sync();
        }
        if (current == Image.openwatt)
            return true;
        Source booted, original;
        bool same;
        if (!booted.open(active) || !original.open(factory) || !compare(booted, original, same))
            return false;
        if (same)
            return true;
        log_notice("ota", "RouterOS has changed; keeping the version that boots now");
    }
    else if (kept != Image.missing)
    {
        log_error("ota", "cannot read the kept RouterOS image ", factory);
        return false;
    }
    if (current != Image.routeros || !sync() || !rename(active, factory))
        return false;
    if (link(factory, active))
        return sync();
    if (!rename(factory, active))
        log_error("ota", "RouterBOOT has no boot file; RouterOS is kept as ", factory);
    return false;
}

// Deletes the previous image if space is short. If that is not enough, the active one must be replaced instead.
bool make_room(ulong size, Image current, out bool replace_active)
{
    ulong free;
    if (!free_space(free))
        return false;
    if (size <= free)
        return true;
    const recyclable = file_size(previous), replaceable = current == Image.openwatt ? file_size(active) : 0;
    if (size > free + recyclable + replaceable)
    {
        log_error("ota", "YAFFS free bytes ", free, " below OTA image bytes ", size);
        return false;
    }
    if (recyclable)
    {
        if (!remove(previous) || !sync() || !free_space(free))
            return false;
        log_notice("ota", "removed previous OpenWatt image to make room for staging");
    }
    replace_active = size > free;
    return !replace_active || replaceable != 0;
}

int restore(bool stock)
{
    if (image_kind(stock ? factory : previous) != (stock ? Image.routeros : Image.openwatt))
        return -1;
    auto current = image_kind(active);
    if (current == Image.routeros && (!set_boot_mode(BootDevice.flash_then_ethernet) || !protect_factory(current)))
        return -1;
    // Factory restoration leaves a retained OpenWatt revision alone.
    const keep = current == Image.openwatt && (!stock || image_kind(previous) != Image.openwatt);
    if (!remove(stage) || !(stock ? link(factory, stage) : rename(previous, selected)))
        return -1;
    const result = activate(stock ? stage : selected, keep);
    if (result == 0 && current == Image.missing && !set_boot_mode(BootDevice.flash_then_ethernet))
        return ota_activation_unknown;
    return result;
}

int activate(const(char)[] source, bool keep_current)
{
    if (keep_current && (!remove(saved) || !link(active, saved)))
        return -1;
    const result = publish(source);
    if (result == 0 && keep_current && (!rename(saved, previous) || !sync()))
        return ota_activation_unknown;
    return result;
}

int publish(const(char)[] source)
{
    if (!sync())
        return -1;
    return rename(source, active) && sync() ? 0 : ota_activation_unknown;
}

bool recover_previous()
{
    // A restore that never published still holds the previous image under its working name.
    if (image_kind(selected) != Image.missing)
        return remove(saved) && rename(selected, previous) && sync();

    const kept = image_kind(saved);
    if (kept == Image.missing)
        return true;
    // Publishing consumes .next. If it is still there, the new image was never selected and the older backup stays.
    if (kept == Image.openwatt && image_kind(stage) == Image.missing && !rename(saved, previous))
        return false;
    // A cut can leave the working name on both the image and a link to it, which would hold on to its space.
    return remove(saved) && sync();
}

// An image in a file or in memory.
struct Source
{
nothrow @nogc:
    fs.File file;
    const(ubyte)[] memory;
    ulong size;

    this(const(ubyte)[] image)
    {
        memory = image;
        size = image.length;
    }

    ~this()
    {
        if (file.is_open())
            perform((ref r) => fs.close(r, file));
    }

    fs.Result open(const(char)[] path)
    {
        fs.FileAttributes attributes;
        const result = perform((ref r) => fs.get_file_attributes(r, path, attributes));
        if (!result)
            return result;
        if (attributes.attributes & (fs.FileAttributeFlag.Directory | fs.FileAttributeFlag.Symlink))
            return fs.InternalResult.unsupported;
        size = attributes.size;
        return perform((ref r) => fs.open(r, file, path, fs.FileOpenMode.ReadExisting));
    }

    // Null if the range cannot be read. The buffer is used only when the image is in a file.
    const(ubyte)[] read(ulong offset, return scope ubyte[] buffer)
    {
        if (offset > size || buffer.length > size - offset)
            return null;
        if (memory)
            return memory[cast(size_t)offset .. $][0 .. buffer.length];
        size_t bytes;
        return perform((ref r) => fs.read_at(r, file, buffer, offset), &bytes) && bytes == buffer.length ? buffer : null;
    }
}

Image image_kind(const(char)[] path)
{
    Source image;
    const opened = image.open(path);
    return opened ? classify(image) : fs.missing(opened) ? Image.missing : Image.invalid;
}

version (HapAx2)
{
    // RouterBOOT starts a plain ELF on this board; tools/check-routerboot-elf.py checks the same fields at build time.
    Image classify(ref Source image)
    {
        enum uint load_address = 0x0110_0000, elf_header_size = 64, program_header_size = 56, section_header_size = 64;
        static immutable ubyte[7] ident = [0x7f, 'E', 'L', 'F', 2, 1, 1];

        ubyte[128] buffer = void;
        auto header = image.read(0, buffer[0 .. elf_header_size + program_header_size]);
        if (!header || header[0 .. 7] != ident[] || field!ushort(header, 16) != 2 || field!ushort(header, 18) != 183 ||
            field!ulong(header, 24) != load_address || field!ulong(header, 32) != elf_header_size ||
            field!ushort(header, 54) != program_header_size || field!ushort(header, 56) != 1 ||
            field!ushort(header, 58) != section_header_size)
            return Image.invalid;
        auto segment = header[elf_header_size .. $];
        const offset = field!ulong(segment, 8), stored = field!ulong(segment, 32), loaded = field!ulong(segment, 40);
        if (field!uint(segment, 0) != 1 || field!ulong(segment, 16) != load_address || offset < header.length ||
            stored == 0 || offset > image.size || stored > image.size - offset)
            return Image.invalid;

        const names_header = field!ulong(header, 40) + section_header_size * field!ushort(header, 62);
        auto section = image.read(names_header, buffer[0 .. section_header_size]);
        if (!section || field!ulong(section, 32) > buffer.length)
            return Image.invalid;
        auto names = image.read(field!ulong(section, 24), buffer[0 .. cast(size_t)field!ulong(section, 32)]);
        if (!names)
            return Image.invalid;
        // RouterOS adds this section to its own kernel. Ours is loaded whole from the file.
        if (contains(cast(const(char)[])names, "\0kernparm\0"))
            return Image.routeros;
        return stored == loaded ? Image.openwatt : Image.invalid;
    }
}
else
{
    Image classify(ref Source image)
    {
        ubyte[28] buffer = void;
        auto header = image.read(0, buffer[]);
        if (!header || field!uint(header, 0) != 0xBAD0F11E || field!uint(header, 4) != image.size - 8)
            return Image.invalid;
        if (header[8 .. 14] == [25, 0, 0, 0, 0, 0])
        {
            auto name = cast(const(char)[])header[20 .. 28];
            if (header[14 .. 16] == [18, 0] && name == "routeros")
                return Image.routeros;
            version (HapAc2)
                if (header[14 .. 20] == [1, 0, 36, 0, 0, 0] && name == "system\0\0")
                    return Image.routeros;
        }

        // The parts tools/pack-routerboot-npk.py writes.
        ulong offset = 8;
        foreach (ushort kind; [22, 21, 4])
        {
            auto part = image.read(offset, buffer[0 .. 6]);
            if (!part || field!ushort(part, 0) != kind)
                return Image.invalid;
            const length = field!uint(part, 2);
            offset += part.length;
            if (length > image.size - offset || (kind == 4 && !has_kernel(image, offset)))
                return Image.invalid;
            offset += length;
        }
        return offset == image.size ? Image.openwatt : Image.invalid;
    }

    // RouterBOOT takes the kernel from the first stored DEFLATE block.
    bool has_kernel(ref Source image, ulong offset)
    {
        ubyte[52] buffer = void;
        auto block = image.read(offset, buffer[0 .. 7]);
        if (!block || block[0] != 0x78 || (block[2] & 0xfe) || field!ushort(block, 5) != cast(ushort)~field!ushort(block, 3))
            return false;
        const end = offset + block.length + field!ushort(block, 3);
        offset += block.length;
        while (offset < end)
        {
            auto entry = image.read(offset, buffer[0 .. 30]);
            if (!entry)
                return false;
            const size = field!uint(entry, 24), name_size = field!ushort(entry, 28);
            offset += entry.length;
            auto name = image.read(offset, buffer[0 .. min(name_size, buffer.length)]);
            offset += name_size;
            if (cast(const(char)[])name == "boot/kernel")
                return is_our_elf(image.read(offset, buffer[]));
            offset += size;
        }
        return false;
    }

    bool is_our_elf(const(ubyte)[] header)
    {
        static immutable ubyte[7] ident = [0x7f, 'E', 'L', 'F', 1, 1, 1];
        if (!header || header[0 .. 7] != ident[])
            return false;
        version (HapAc2)
            return field!ushort(header, 18) == 40 && field!uint(header, 24) == 0 && field!uint(header, 36) == 0x0500_0200;
        else
            return field!ushort(header, 18) == 8;
    }
}

T field(T)(const(ubyte)[] data, size_t at)
    => littleEndianToNative!T(data[at .. $][0 .. T.sizeof]);

bool write_file(const(char)[] path, const(ubyte)[] data)
{
    fs.File file;
    if (!perform((ref r) => fs.open(r, file, path, fs.FileOpenMode.WriteTruncate)))
        return false;
    const written = transfer!(fs.write)(file, data) && perform((ref r) => fs.flush(r, file));
    return perform((ref r) => fs.close(r, file)) && written;
}

// Goes in pieces, so that other file requests are served in between.
bool transfer(alias operation, T)(ref fs.File file, T[] data)
{
    while (data.length)
    {
        const count = min(data.length, 4096);
        size_t bytes;
        if (!perform((ref r) => operation(r, file, data[0 .. count]), &bytes) || bytes != count)
            return false;
        data = data[count .. $];
    }
    return true;
}

bool holds(const(char)[] path, ref Source image)
{
    Source file;
    bool same;
    return file.open(path) && compare(file, image, same) && same;
}

// False if either cannot be read.
bool compare(ref Source a, ref Source b, out bool same)
{
    if (a.size != b.size)
        return true;
    ubyte[2048] a_buffer = void, b_buffer = void;
    for (ulong offset; offset < a.size;)
    {
        const count = cast(size_t)min(a.size - offset, a_buffer.length);
        auto x = a.read(offset, a_buffer[0 .. count]), y = b.read(offset, b_buffer[0 .. count]);
        if (!x || !y)
            return false;
        if (x != y)
            return true;
        offset += count;
    }
    same = true;
    return true;
}

bool set_boot_mode(BootDevice mode)
{
    struct Settings
    {
        BootDevice mode;
        bool verified;
    }
    static void apply(void* context, fs.FileRequest*) nothrow @nogc
    {
        auto settings = cast(Settings*)context;
        BootDevice readback;
        settings.verified = access_boot_device(readback, &settings.mode) && readback == settings.mode;
        _waiting = false;
        ring(_doorbell);
    }

    auto settings = Settings(mode);
    if (queue_flash_work(&apply, &settings))
    {
        _waiting = true;
        yield();
    }
    if (!settings.verified)
        log_error("ota", "could not confirm RouterBOOT boot mode");
    return settings.verified;
}

bool free_space(out ulong bytes)
{
    fs.FileVolumeInfo volume;
    if (!perform((ref r) => fs.get_volume_info(r, root, volume)))
        return false;
    bytes = volume.total - volume.used;
    return true;
}

ulong file_size(const(char)[] path)
{
    fs.FileAttributes attributes;
    return perform((ref r) => fs.get_file_attributes(r, path, attributes)) ? attributes.size : 0;
}

bool link(const(char)[] source, const(char)[] destination)
    => perform((ref r) => fs.hard_link(r, source, destination)).succeeded;

bool rename(const(char)[] source, const(char)[] destination)
    => perform((ref r) => fs.rename_file(r, source, destination)).succeeded;

bool remove(const(char)[] path)
{
    const result = perform((ref r) => fs.delete_file(r, path));
    return result || fs.missing(result);
}

bool sync()
    => perform((ref r) => fs.sync_namespace(r, root)).succeeded;

fs.Result perform(scope void delegate(ref fs.FileRequest) nothrow @nogc submit, size_t* bytes = null)
{
    fs.FileRequest request;
    request.callback = delegate(ref fs.FileRequest) nothrow @nogc
    {
        _waiting = false;
        ring(_doorbell);
    };
    submit(request);
    if (request.pending())
    {
        _waiting = true;
        yield();
    }
    if (bytes)
        *bytes = request.bytes();
    return request.result();
}
