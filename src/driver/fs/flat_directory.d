module driver.fs.flat_directory;

version (fs):

import urt.result : InternalResult, Result;

import manager.fs : not_found;

nothrow @nogc:

// Directory entries synthesized from the slash-separated names a flat Backend's scan_open/scan_read/scan_close report.
struct FlatDirectory
{
nothrow @nogc:

    Result open(alias Backend, bool virtual_prefix = false)(const(char)[] path, out int fd)
    {
        size_t begin = 0, end = path.length;
        while (begin < end && path[begin] == '/')
            ++begin;
        while (end > begin && path[end - 1] == '/')
            --end;
        const(char)[] relative = path[begin .. end];
        if (relative == ".")
            relative = null;
        if (relative.length >= _prefix.length)
            return InternalResult.invalid_parameter;

        static if (!virtual_prefix)
        {
            if (relative.length)
            {
                Result found = find!Backend(relative, true);
                if (!found)
                    return found;
            }
        }

        fd = Backend.scan_open();
        if (fd < 0)
            return InternalResult.failed;
        _prefix[0 .. relative.length] = relative[];
        _prefix_length = cast(ubyte)relative.length;
        if (relative.length)
        {
            _prefix[relative.length] = '/';
            ++_prefix_length;
        }
        _seen_count = 0;
        return Result.success;
    }

    Result read(alias Backend)(int fd, char[] buffer, out const(char)[] name, out ulong size, out bool is_dir, out bool end)
    {
        const(char)[] prefix = _prefix[0 .. _prefix_length];
        for (;;)
        {
            ptrdiff_t length = Backend.scan_read(fd, buffer, size);
            if (length < 0)
                return InternalResult.failed;
            if (length == 0)
            {
                end = true;
                return Result.success;
            }

            const(char)[] path = buffer[0 .. length];
            if (path.length <= prefix.length || path[0 .. prefix.length] != prefix)
                continue;
            const(char)[] child = path[prefix.length .. $];

            size_t slash = 0;
            while (slash < child.length && child[slash] != '/')
                ++slash;
            if (slash == child.length)
            {
                name = child;
                return Result.success;
            }

            child = child[0 .. slash];
            if (seen(child))
                continue;
            name = child;
            size = 0;
            is_dir = true;
            return Result.success;
        }
    }

    // Only a scan that completes without the name proves it absent.
    static Result find(alias Backend)(const(char)[] path, bool directory = false)
    {
        int fd = Backend.scan_open();
        if (fd < 0)
            return InternalResult.failed;
        scope (exit) Backend.scan_close(fd);

        char[256] buffer = void;
        for (;;)
        {
            ulong size;
            ptrdiff_t length = Backend.scan_read(fd, buffer[], size);
            if (length < 0)
                return InternalResult.failed;
            if (length == 0)
                return not_found;
            const(char)[] name = buffer[0 .. length];
            if (directory ? name.length > path.length && name[0 .. path.length] == path && name[path.length] == '/' : name == path)
                return Result.success;
        }
    }

private:
    ubyte _prefix_length;
    ubyte _seen_count;
    char[64] _prefix = void;
    // Uncached child names can occur again after the cache fills.
    char[32][8] _seen = void;
    ubyte[8] _seen_lengths = void;

    bool seen(const(char)[] child)
    {
        foreach (i; 0 .. _seen_count)
        {
            if (_seen_lengths[i] == child.length && _seen[i][0 .. child.length] == child)
                return true;
        }
        if (child.length <= _seen[0].length && _seen_count < _seen.length)
        {
            _seen[_seen_count][0 .. child.length] = child[];
            _seen_lengths[_seen_count] = cast(ubyte)child.length;
            ++_seen_count;
        }
        return false;
    }
}
