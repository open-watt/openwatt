module driver.esp32.crash;

version (CoreDump):
version (fs):

import urt.log;
import urt.mem;
import urt.result : Result;
import urt.string.ascii : is_numeric;

import manager.fs;

nothrow @nogc:


alias log = Log!"crash";

enum uint kept_dumps = 2;

void export_pending_crash_dump()
{
    CrashExport* job = alloc!CrashExport();
    if (!job)
    {
        log.error("out of memory exporting the crash dump");
        return;
    }
    job.request.callback = &job.request_done;
    job.transfer.callback = &job.sequence_loaded;
    load_file(job.transfer, "crash.seq");
}


private:

struct CrashExport
{
nothrow @nogc:
    @disable this(this);

    enum Step : ubyte { open_directory, read_directory, close_directory, remove, open, write, flush, close }

    FileTransfer transfer;
    FileRequest request;
    File file;
    Directory directory;
    DirEntry entry;
    size_t size;
    size_t offset;
    size_t chunk_start;
    size_t chunk_end;
    Result flushed;
    uint number;
    uint newest;
    uint[16] stale;
    ubyte count;
    ubyte removed;
    Step step;
    bool exported;
    bool abandoned;
    char[21] path;
    char[10] sequence;
    ubyte[1024] buffer;

    void sequence_loaded(ref FileTransfer t)
    {
        uint value;
        foreach (char c; cast(const(char)[])t.data)
        {
            if (!c.is_numeric)
                continue;
            if (value > (uint.max - cast(uint)(c - '0')) / 10)
            {
                value = uint.max;
                break;
            }
            value = value * 10 + cast(uint)(c - '0');
        }
        free(t.data);
        t.data = null;
        number = value < uint.max ? value + 1 : value;
        prune(number - 1);
    }

    void sequence_saved(ref FileTransfer t)
    {
        if (!t.result)
        {
            log.error("could not record crash dump sequence");
            return finish();
        }
        if (!urt_crash_dump_clear())
        {
            log.error("could not clear exported crash dump");
            return finish();
        }
        log.warning("saved crash dump ", path[], " (", size, " bytes)");
        exported = true;
        prune(number);
    }

    // the newest kept_dumps stay and every older one goes, whatever numbers are already missing
    void prune(uint newest_kept)
    {
        if (newest_kept <= kept_dumps)
            return pruned();
        newest = newest_kept;
        count = 0;
        open(arm(Step.open_directory), directory, null);
    }

    void pruned()
    {
        if (exported || !urt_crash_dump_size(&size) || size == 0)
            return finish();
        dump_path(path, number);
        open(arm(Step.open), file, path[], FileOpenMode.WriteTruncate, FileOpenFlags.Sequential);
    }

    void request_done(ref FileRequest r)
    {
        Result result = r.result;
        final switch (step)
        {
            case Step.open_directory:
                if (!result)
                    return pruned();
                return read(arm(Step.read_directory), directory, entry);
            case Step.read_directory:
                if (result && !r.at_end)
                {
                    uint n;
                    if (dump_number(entry.name, n) && n <= newest - kept_dumps)
                        stale[count++] = n;
                    if (count < stale.length)
                        return read(r, directory, entry);
                }
                return close(arm(Step.close_directory), directory);
            case Step.close_directory:
                removed = 0;
                return remove_next();
            case Step.remove:
                if (!result)
                    return pruned();
                ++removed;
                return remove_next();
            case Step.open:
                if (!result)
                {
                    log.error("could not create crash dump ", path[]);
                    return finish();
                }
                return write_next();
            case Step.write:
                if (!result || !r.bytes)
                    return abandon();
                offset += r.bytes;
                return write_next();
            case Step.flush:
                flushed = result;
                return close(arm(Step.close), file);
            case Step.close:
                if (abandoned)
                    return finish();
                if (!flushed || !result)
                {
                    log.error("could not flush crash dump ", path[]);
                    return finish();
                }
                write_number(sequence[], number);
                transfer.callback = &sequence_saved;
                return save_file(transfer, "crash.seq", sequence[]);
        }
    }

    void remove_next()
    {
        if (removed < count)
        {
            dump_path(path, stale[removed]);
            return delete_file(arm(Step.remove), path[]);
        }
        if (count == stale.length)
            return prune(newest);
        pruned();
    }

    void write_next()
    {
        if (offset == chunk_end)
        {
            if (offset == size)
                return flush(arm(Step.flush), file);
            chunk_start = offset;
            chunk_end = offset + (size - offset < buffer.length ? size - offset : buffer.length);
            if (!urt_crash_dump_read(offset, buffer.ptr, chunk_end - chunk_start))
                return abandon();
        }
        write(arm(Step.write), file, buffer[offset - chunk_start .. chunk_end - chunk_start]);
    }

    void abandon()
    {
        log.error("could not save crash dump ", path[]);
        abandoned = true;
        close(arm(Step.close), file);
    }

    ref FileRequest arm(Step next) return
    {
        step = next;
        return request;
    }

    void finish()
    {
        free(&this);
    }
}

void dump_path(ref char[21] path, uint number)
{
    path[0 .. 6] = "crash-";
    write_number(path[6 .. 16], number);
    path[16 .. $] = ".core";
}

bool dump_number(const(char)[] name, out uint number)
{
    if (name.length != 21 || name[0 .. 6] != "crash-" || name[16 .. $] != ".core")
        return false;
    foreach (char c; name[6 .. 16])
    {
        if (!c.is_numeric)
            return false;
        number = number * 10 + cast(uint)(c - '0');
    }
    return true;
}

void write_number(char[] destination, uint value)
{
    foreach_reverse (i; 0 .. destination.length)
    {
        destination[i] = cast(char)('0' + value % 10);
        value /= 10;
    }
}

private extern (C)
{
    bool urt_crash_dump_size(size_t* size);
    bool urt_crash_dump_read(size_t offset, void* buffer, size_t length);
    bool urt_crash_dump_clear();
}
