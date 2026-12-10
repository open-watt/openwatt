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
    job.request.callback = &CrashExport.request_done;
    job.request.user_data = job;
    job.transfer.user_data = job;
    job.transfer.callback = &CrashExport.sequence_loaded;
    if (load_file(job.transfer, "crash.seq") != Result.success)
    {
        job.number = 1;
        job.prune(0);
    }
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

    static void sequence_loaded(ref FileTransfer t)
    {
        auto job = cast(CrashExport*)t.user_data;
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
        job.number = value < uint.max ? value + 1 : value;
        job.prune(job.number - 1);
    }

    static void sequence_saved(ref FileTransfer t)
    {
        auto job = cast(CrashExport*)t.user_data;
        if (!t.result)
        {
            log.error("could not record crash dump sequence");
            return job.finish();
        }
        if (!urt_crash_dump_clear())
        {
            log.error("could not clear exported crash dump");
            return job.finish();
        }
        log.warning("saved crash dump ", job.path[], " (", job.size, " bytes)");
        job.exported = true;
        job.prune(job.number);
    }

    // the newest kept_dumps stay and every older one goes, whatever numbers are already missing
    void prune(uint newest_kept)
    {
        if (newest_kept <= kept_dumps)
            return pruned();
        newest = newest_kept;
        count = 0;
        submit(Step.open_directory, open(request, directory, null));
    }

    void pruned()
    {
        if (exported || !urt_crash_dump_size(&size) || size == 0)
            return finish();
        dump_path(path, number);
        submit(Step.open, open(request, file, path[], FileOpenMode.WriteTruncate, FileOpenFlags.Sequential));
    }

    static void request_done(ref FileRequest r)
    {
        auto job = cast(CrashExport*)r.user_data;
        Result result = r.result;
        final switch (job.step)
        {
            case Step.open_directory:
                if (!result)
                    return job.pruned();
                return job.submit(Step.read_directory, read(r, job.directory, job.entry));
            case Step.read_directory:
                if (result && !r.at_end)
                {
                    uint n;
                    if (dump_number(job.entry.name, n) && n <= job.newest - kept_dumps)
                        job.stale[job.count++] = n;
                    if (job.count < job.stale.length)
                        return job.submit(Step.read_directory, read(r, job.directory, job.entry));
                }
                return job.submit(Step.close_directory, close(r, job.directory));
            case Step.close_directory:
                job.removed = 0;
                return job.remove_next();
            case Step.remove:
                if (!result)
                    return job.pruned();
                ++job.removed;
                return job.remove_next();
            case Step.open:
                if (!result)
                {
                    log.error("could not create crash dump ", job.path[]);
                    return job.finish();
                }
                return job.write_next();
            case Step.write:
                if (!result || !r.bytes)
                    return job.abandon();
                job.offset += r.bytes;
                return job.write_next();
            case Step.flush:
                job.flushed = result;
                return job.submit(Step.close, close(r, job.file));
            case Step.close:
                if (job.abandoned)
                    return job.finish();
                if (!job.flushed || !result)
                {
                    log.error("could not flush crash dump ", job.path[]);
                    return job.finish();
                }
                write_number(job.sequence[], job.number);
                job.transfer.callback = &sequence_saved;
                if (save_file(job.transfer, "crash.seq", job.sequence[]) == Result.success)
                    return;
                log.error("could not record crash dump sequence");
                return job.finish();
        }
    }

    void remove_next()
    {
        if (removed < count)
        {
            dump_path(path, stale[removed]);
            return submit(Step.remove, delete_file(request, path[]));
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
                return submit(Step.flush, flush(request, file));
            chunk_start = offset;
            chunk_end = offset + (size - offset < buffer.length ? size - offset : buffer.length);
            if (!urt_crash_dump_read(offset, buffer.ptr, chunk_end - chunk_start))
                return abandon();
        }
        submit(Step.write, write(request, file, buffer[offset - chunk_start .. chunk_end - chunk_start]));
    }

    void abandon()
    {
        log.error("could not save crash dump ", path[]);
        abandoned = true;
        submit(Step.close, close(request, file));
    }

    void submit(Step next, Result submitted)
    {
        step = next;
        if (submitted == Result.success)
            return;
        log.error("crash dump export stopped: ", submitted.system_code);
        finish();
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
