module driver.linux.supervisor;

version (linux):

import urt.internal.sys.posix : open, close, read, write, fsync, unlink,
                                ssize_t, O_RDONLY, O_WRONLY, O_CREAT, O_TRUNC, O_APPEND,
                                O_NONBLOCK, F_SETFL, fcntl, poll, pollfd, POLLIN, usleep,
                                stat, stat_t;
import urt.internal.stdc.errno : errno, ENOENT, EAGAIN, EINTR;
import urt.io : writeln;
import urt.string.ascii : is_numeric;
import urt.string.format : tconcat;
import urt.time : getTime, MonoTime, seconds, msecs;

import driver.linux.system : install_dir, exit_restart, mode_0755, read_next, write_next, write_slot_file, remove_slot_file, take_number;

nothrow @nogc:

private extern(C) nothrow @nogc
{
    alias pid_t = int;
    pid_t fork();
    int execv(scope const(char)* path, scope const(char*)* argv);
    pid_t waitpid(pid_t pid, int* status, int options);
    int kill(pid_t pid, int sig);
    int pipe(int* fds);
    int dup2(int oldfd, int newfd);
    int setenv(scope const(char)* name, scope const(char)* value, int overwrite);
    int rename(scope const(char)* oldp, scope const(char)* newp);
    void _exit(int code);
}

private enum int SIGKILL = 9;
private enum int backoff_ms = 1000;

// Keep the failure limit across supervisor restarts until the app reports its policy.
private enum int default_commit_secs = 30;   // soak before a probationary slot is trusted
private enum int default_watchdog_ms = 5000;  // no heartbeat within this => app is hung
private enum int default_max_fail = 3;        // probation failures before rollback
__gshared int g_commit_secs = default_commit_secs;
__gshared int g_watchdog_ms = default_watchdog_ms;
__gshared int g_max_fail = default_max_fail;
__gshared const(char)* g_last_end = "started"; // how the previous child ended, handed to the next as OW_LAST_END

// The watchdog/launcher. Picks the slot to run (staged update on probation, else
// last-known-good), runs it, and rolls back to good if a probationary slot crashes,
// hangs, or exits early before it proves itself healthy. Never returns while the app
// keeps restarting; returns only on a clean (exit 0) stop or fatal setup error.
int run_supervisor(string[] args)
{
    if (!install_dir().length)
    {
        slog("cannot resolve install directory");
        return 1;
    }

    setup_logging();

    int good, fail;
    int backoff_streak;
    if (!read_state(good, fail, &g_max_fail))
    {
        slog("cannot read slot state");
        return 1;
    }
    if (!good)
    {
        if (!bootstrap_slot1())
        {
            slog("bootstrap of slot 1 failed");
            return 1;
        }
        good = 1;
        fail = 0;
        if (persist_state(good, fail) != 0)
            return 1;
        slog("bootstrapped slot 1 from running image");
    }

    for (;;)
    {
        int target = launch_slot(good, fail);
        bool probation = target != good;

        slog(tconcat("launching slot ", target, probation ? " (on probation)" : ""));

        bool committed;
        EndKind end = launch_and_monitor(target, probation, good, fail, args, committed);

        final switch (end)
        {
            case EndKind.clean:
                slog("app exited cleanly; supervisor stopping");
                return 0;

            case EndKind.restart:
                g_last_end = "stopped";
                continue;

            case EndKind.failed:
                g_last_end = "crashed";
                if (!committed && probation)
                    record_failure(good, fail);

                // a slot that soaked (committed) before crashing restarts promptly;
                // one that keeps crashing on startup backs off, capped, to avoid a hot loop.
                backoff_streak = committed ? 0 : backoff_streak + 1;
                int shift = backoff_streak < 5 ? backoff_streak : 5;
                int delay_ms = backoff_ms << shift;
                if (delay_ms > 30_000)
                    delay_ms = 30_000;
                usleep(delay_ms * 1000);
                continue;
        }
    }
}


package bool read_state(out int good, out int fail, int* max_fail = null)
{
    int saved_good, saved_fail, saved_limit;
    if (!read_record("openwatt.rollback", saved_good, saved_fail, &saved_limit))
        return false;

    // Recovery vetoes an uncertain change of slot. For the same slot, the primary
    // holds the latest failure count and policy even if an old unlink was lost.
    int limit;
    if (!read_record("openwatt.state", good, fail, &limit))
        return false;
    if (saved_good && saved_good != good)
    {
        good = saved_good;
        fail = saved_fail;
        limit = saved_limit;
    }
    if (max_fail && limit)
        *max_fail = limit;
    return true;
}

private:

bool read_record(string name, out int good, out int fail, int* limit)
{
    char[4096] pb = void;
    const(char)* p = zname(pb, name);
    if (!p)
        return false;
    int fd = open(p, O_RDONLY, 0);
    if (fd < 0)
        return errno == ENOENT;
    char[256] buf = void;
    ssize_t n = read(fd, buf.ptr, buf.length);
    close(fd);
    return n > 0 && n < buf.length && parse_state(buf[0 .. n], good, fail, limit);
}

enum EndKind { clean, restart, failed }

EndKind launch_and_monitor(int target, bool probation, ref int good, ref int fail, string[] args, ref bool committed)
{
    committed = false;

    int[2] fds;
    if (pipe(fds.ptr) != 0)
    {
        slog("pipe() failed");
        return EndKind.failed;
    }
    int rd = fds[0], wr = fds[1];

    pid_t pid = fork();
    if (pid < 0)
    {
        close(rd);
        close(wr);
        slog("fork() failed");
        return EndKind.failed;
    }

    if (pid == 0)
    {
        close(rd);

        char[24] fdbuf = void, slotbuf = void;
        setenv("OW_WATCHDOG_FD", int_to_z(fdbuf, wr), 1);
        setenv("OW_SLOT", int_to_z(slotbuf, target), 1);
        setenv("OW_LAST_END", g_last_end, 1);

        char[4096] pathbuf = void;
        const(char)* slot = slot_path_z(pathbuf, target);

        // argv = slot binary + forwarded args (drop argv[0] and the --supervise flag)
        char[4096] argbuf = void;
        const(char)*[64] argv = void;
        size_t ab = 0, ai = 0;
        argv[ai++] = slot;
        foreach (a; args.length > 1 ? args[1 .. $] : null)
        {
            if (a == "--supervise" || a.length == 0)
                continue;
            if (ab + a.length + 1 > argbuf.length || ai + 1 >= argv.length)
                break;
            argbuf[ab .. ab + a.length] = a[];
            argbuf[ab + a.length] = '\0';
            argv[ai++] = &argbuf[ab];
            ab += a.length + 1;
        }
        argv[ai] = null;

        execv(slot, argv.ptr);
        _exit(127); // exec failed
    }

    close(wr);
    if (fcntl(rd, F_SETFL, O_NONBLOCK) < 0)
    {
        close(rd);
        kill(pid, SIGKILL);
        reap(pid);
        return EndKind.failed;
    }

    EndKind result = monitor_child(pid, rd, target, probation, good, fail, committed);
    close(rd);
    return result;
}

enum Watchdog { heartbeat, timeout, closed, retry, error }

Watchdog watch_child(int rd, ref char[256] line, ref size_t linelen, int good, int fail)
{
    pollfd pfd;
    pfd.fd = rd;
    pfd.events = POLLIN;
    int pr = poll(&pfd, 1, g_watchdog_ms);
    if (pr < 0)
        return errno == EINTR ? Watchdog.retry : Watchdog.error;
    if (!pr)
        return Watchdog.timeout;

    bool received;
    ubyte[256] buf = void;
    for (;;)
    {
        ssize_t n = read(rd, buf.ptr, buf.length);
        if (n > 0)
        {
            received = true;
            // any byte is liveness; complete lines may carry a policy push ("cfg ...")
            foreach (b; buf[0 .. n])
            {
                if (b == '\n')
                {
                    apply_cfg(line[0 .. linelen], good, fail);
                    linelen = 0;
                }
                else if (linelen < line.length)
                    line[linelen++] = cast(char)b;
            }
            continue;
        }
        if (!n)
            return Watchdog.closed;
        if (errno == EINTR)
            continue;
        if (errno != EAGAIN)
            return Watchdog.error;
        return received ? Watchdog.heartbeat : Watchdog.retry;
    }
}

EndKind monitor_child(pid_t pid, int rd, int target, bool probation, ref int good, ref int fail, ref bool committed)
{
    MonoTime start = getTime();
    char[256] line = void;
    size_t linelen = 0;

    for (;;)
    {
        Watchdog event = watch_child(rd, line, linelen, good, fail);
        final switch (event)
        {
            case Watchdog.retry: continue;
            case Watchdog.closed: return reap_status(pid);
            case Watchdog.timeout:
            case Watchdog.error:
                slog(event == Watchdog.timeout ? "heartbeat timed out; killing app" : "watchdog failed; killing app");
                kill(pid, SIGKILL);
                reap(pid);
                return EndKind.failed;
            case Watchdog.heartbeat: break;
        }

        if (probation && !committed && getTime() - start >= seconds(g_commit_secs))
            committed = promote(target, good, fail);
    }
}

bool promote(int target, ref int good, ref int fail)
{
    // A later directory sync (even from the child) can persist an unconfirmed rename.
    // Save the previous state first so a restart never has to infer which slot won.
    if (write_slot_file("openwatt.rollback", state_text(good, fail, g_max_fail)) != 0)
    {
        slog("cannot save previous slot state; retrying");
        return false;
    }
    int result = persist_state(target, 0);
    if (result != 0)
    {
        import urt.driver.ota : ota_activation_unknown;
        if (result == ota_activation_unknown && persist_state(good, fail) != 0)
            slog("cannot confirm restoration of previous slot state");
        slog(tconcat("slot ", target, " soaked but state write failed; retrying"));
        return false;
    }
    good = target;
    fail = 0;
    slog(tconcat("slot ", target, " soaked ", g_commit_secs, "s; now good"));
    return true;
}

void apply_cfg(const(char)[] line, int good, int fail)
{
    if (line.length < 4 || line[0 .. 4] != "cfg ")
        return;
    int c = parse_field(line, "commit=");
    int w = parse_field(line, "watchdog=");
    int m = parse_field(line, "maxfail=");
    bool changed;
    if (c > 0 && c != g_commit_secs) { g_commit_secs = c; changed = true; }
    if (w > 0 && w != g_watchdog_ms) { g_watchdog_ms = w; changed = true; }
    if (m > 0 && m != g_max_fail)
    {
        if (persist_state(good, fail, m) == 0)
        {
            g_max_fail = m;
            changed = true;
        }
        else
            slog("cannot persist new probation limit");
    }
    if (changed)
        slog(tconcat("adopted policy: commit=", g_commit_secs, "s watchdog=", g_watchdog_ms, "ms maxfail=", g_max_fail));
}

EndKind reap_status(pid_t pid)
{
    // EOF can precede exit, or the child may have closed the pipe and kept running.
    enum WNOHANG = 1;
    MonoTime start = getTime();
    int status;
    for (;;)
    {
        int result = waitpid(pid, &status, WNOHANG);
        if (result == pid)
            break;
        if (result < 0 && errno != EINTR)
            return EndKind.failed;
        if (getTime() - start >= msecs(250))
        {
            slog("watchdog closed but app still running; killing app");
            kill(pid, SIGKILL);
            reap(pid);
            return EndKind.failed;
        }
        if (!result)
            usleep(10_000);
    }
    if ((status & 0x7f) == 0) // WIFEXITED
    {
        int code = (status >> 8) & 0xff;
        if (code == 0)
            return EndKind.clean;
        if (code == exit_restart)
            return EndKind.restart;
        slog(tconcat("app exited with code ", code));
        return EndKind.failed;
    }
    slog(tconcat("app terminated by signal ", status & 0x7f));
    return EndKind.failed;
}

void reap(pid_t pid)
{
    int status;
    while (waitpid(pid, &status, 0) < 0)
    {
        if (errno != EINTR)
        {
            slog("cannot reap child");
            break;
        }
    }
}


// ---- state / staging files (the supervisor solely owns openwatt.state) ----

void record_failure(int good, ref int fail)
{
    ++fail;
    if (persist_state(good, fail) != 0)
    {
        slog("failed to persist probation failure");
        if (fail >= g_max_fail && write_next(0) != 0)
            slog("failed to retire exhausted probation marker");
    }
}

// Only retire markers between children. A live child may already have staged its successor.
int launch_slot(int good, ref int fail)
{
    int pending;
    bool malformed;
    if (!read_next(pending, &malformed))
    {
        if (!malformed)
            slog("cannot read slot marker; launching known good");
        else if (write_next(0) == 0)
            slog("retired malformed slot marker");
        else
            slog("cannot retire malformed slot marker");
        return good;
    }
    if (fail >= g_max_fail)
    {
        // The failure budget spans replacements. Persist removal before resetting it.
        if (write_next(0) == 0 && persist_state(good, 0) == 0)
        {
            slog(tconcat("probation failed ", fail, "x; rolled back to slot ", good));
            fail = 0;
        }
        else
            slog("failed to persist rollback");
        return good;
    }
    if (pending == good && write_next(0) != 0)
        slog("failed to retire committed marker");
    return pending ? pending : good;
}

bool parse_state(const(char)[] text, out int good, out int fail, int* max_fail)
{
    // Keep fail last so a truncated new record cannot look like a complete legacy pair.
    int limit;
    if (!take_number(text, "good=", good) || !good)
        return false;
    if (take_number(text, "limit=", limit) && !limit)
        return false;
    if (!take_number(text, "fail=", fail) || text.length)
        return false;
    if (max_fail && limit)
        *max_fail = limit;
    return true;
}

const(char)[] state_text(int good, int fail, int limit)
{
    return tconcat("good=", good, "\nlimit=", limit, "\nfail=", fail, "\n");
}

int persist_state(int good, int fail, int limit = 0)
{
    int result = write_slot_file("openwatt.state", state_text(good, fail, limit ? limit : g_max_fail));
    if (result != 0)
        return result;
    import urt.driver.ota : ota_activation_unknown;
    // The primary is durable. A recovered backup can still veto a slot change,
    // but cannot undo a charge or policy update for the same slot.
    int cleanup = remove_slot_file("openwatt.rollback");
    if (cleanup == ota_activation_unknown)
        slog("slot state durable; recovery file removal not confirmed");
    return cleanup == -1 ? -1 : 0;
}

bool bootstrap_slot1()
{
    char[4096] db = void;
    const(char)* dst = slot_path_z(db, 1);
    if (!dst)
        return false;
    int in_ = open("/proc/self/exe", O_RDONLY, 0);
    if (in_ < 0)
        return false;
    int out_ = open(dst, O_WRONLY | O_CREAT | O_TRUNC, mode_0755);
    if (out_ < 0)
    {
        close(in_);
        return false;
    }
    bool ok = true;
    ubyte[65536] buf = void;
    for (;;)
    {
        ssize_t n = read(in_, buf.ptr, buf.length);
        if (n < 0) { ok = false; break; }
        if (n == 0) break;
        ssize_t off = 0;
        while (off < n)
        {
            ssize_t w = write(out_, buf.ptr + off, n - off);
            if (w <= 0) { ok = false; break; }
            off += w;
        }
        if (!ok) break;
    }
    ok = ok && fsync(out_) == 0;
    ok = close(out_) == 0 && ok;
    close(in_);
    return ok;
}


// ---- small helpers ----

int parse_field(const(char)[] s, const(char)[] key)
{
    for (size_t i = 0; i + key.length <= s.length; ++i)
    {
        if (s[i .. i + key.length] == key)
        {
            int v = 0;
            size_t j = i + key.length;
            while (j < s.length && s[j].is_numeric)
                v = v * 10 + (s[j++] - '0');
            return v;
        }
    }
    return 0;
}

size_t cstrlen(const(char)* s)
{
    size_t n = 0;
    while (s[n])
        ++n;
    return n;
}

const(char)* int_to_z(char[] buf, int v)
{
    size_t i = buf.length;
    buf[--i] = '\0';
    if (v == 0)
        buf[--i] = '0';
    else
    {
        uint x = v;
        while (x)
        {
            buf[--i] = cast(char)('0' + x % 10);
            x /= 10;
        }
    }
    return &buf[i];
}

const(char)* zname(char[] buf, const(char)[] name)
{
    const(char)[] dir = install_dir();
    if (dir.length + name.length + 1 > buf.length)
        return null;
    buf[0 .. dir.length] = dir[];
    buf[dir.length .. dir.length + name.length] = name[];
    buf[dir.length + name.length] = '\0';
    return buf.ptr;
}

const(char)* slot_path_z(char[] buf, int n)
{
    char[24] nb = void;
    const(char)* ns = int_to_z(nb, n);
    size_t nlen = cstrlen(ns);
    const(char)[] dir = install_dir();
    const(char)[] base = "openwatt.";
    if (dir.length + base.length + nlen + 1 > buf.length)
        return null;
    size_t o = 0;
    buf[o .. o + dir.length] = dir[]; o += dir.length;
    buf[o .. o + base.length] = base[]; o += base.length;
    buf[o .. o + nlen] = ns[0 .. nlen]; o += nlen;
    buf[o] = '\0';
    return buf.ptr;
}

// Redirect our (and inherited children's) stdout+stderr to a persistent log so app
// output and crash dumps survive across restarts for follow-up investigation.
void setup_logging()
{
    char[4096] pb = void, ob = void;
    const(char)* logp = zname(pb, "openwatt.log");
    if (!logp)
        return;

    stat_t st;
    if (stat(logp, &st) == 0 && st.st_size > 16 * 1024 * 1024)
    {
        const(char)* oldp = zname(ob, "openwatt.log.1");
        if (oldp)
            rename(logp, oldp);
    }

    int fd = open(logp, O_WRONLY | O_CREAT | O_APPEND, mode_0755);
    if (fd < 0)
        return;
    dup2(fd, 1);
    dup2(fd, 2);
    if (fd > 2)
        close(fd);
}

void slog(const(char)[] msg)
{
    import urt.io : flush;
    import urt.time : getDateTime;
    writeln(getDateTime(), " [ota-supervisor] ", msg);
    flush();
}


version (unittest)
EndKind test_child(int code, bool push)
{
    import driver.linux.system : supervisor_attach, ota_push_policy;
    int[2] fds;
    assert(pipe(fds.ptr) == 0);
    assert(fcntl(fds[0], F_SETFL, O_NONBLOCK) >= 0);
    pid_t pid = fork();
    assert(pid >= 0);
    if (!pid)
    {
        close(fds[0]);
        if (push)
        {
            char[24] fd = void;
            setenv("OW_WATCHDOG_FD", int_to_z(fd, fds[1]), 1);
            supervisor_attach();
            ota_push_policy(default_commit_secs, default_watchdog_ms, 1);
        }
        close(fds[1]);
        if (code < 0)
        {
            usleep(2_000_000);
            _exit(0);
        }
        _exit(code);
    }
    close(fds[1]);
    int good = 1, fail, status;
    bool committed;
    bool probation = code != 0;
    EndKind end = monitor_child(pid, fds[0], probation ? 2 : 1, probation, good, fail, committed);
    close(fds[0]);
    assert(!committed && good == 1 && waitpid(pid, &status, 1) < 0);
    return end;
}

unittest
{
    import driver.linux.system : with_test_install, sync_faults, write_faults;
    import urt.internal.sys.posix : mkdir, rmdir;

    int saved_limit = g_max_fail, saved_timeout = g_watchdog_ms;
    scope(exit)
    {
        g_max_fail = saved_limit;
        g_watchdog_ms = saved_timeout;
    }

    {
        int good, fail, limit = default_max_fail;
        enum record = "good=17\nlimit=5\nfail=2\n";
        foreach (i; 1 .. record.length)
            assert(!parse_state(record[0 .. i], good, fail, &limit));
        assert(parse_state("good=17\nfail=2\n", good, fail, &limit));
        assert(good == 17 && fail == 2 && limit == default_max_fail);
        assert(parse_state(record, good, fail, &limit));
        assert(good == 17 && fail == 2 && limit == 5);
        assert(parse_field(record, "good=") == 17 && parse_field(record, "fail=") == 2);
        static foreach (bad; ["good=1\nmaxfail=4\n", "good=1\nfail=\n", "good=1\nfail=-1\n",
                            "good=1\nlimit=0\nfail=2\n", "good=1\nfail=2147483648\n", "good=4294967297\nfail=0\n",
                            "good=1\nlimit=2147483648\nfail=1\n", "good=1\nfail=1x\n", record ~ "x", record ~ "fail=0\n"])
            assert(!parse_state(bad, good, fail, &limit));
    }

    with_test_install({
        int good = 1, fail = 1, pending;
        g_max_fail = 2;
        assert(write_slot_file("openwatt.state", "good=1\nlimit=2\nfail=") == 0);
        assert(!read_state(good, fail, &g_max_fail));
        assert(write_slot_file("openwatt.state", "good=1\nfail=1\n") == 0);
        assert(read_state(good, fail, &g_max_fail) && good == 1 && fail == 1 && g_max_fail == 2);
        assert(persist_state(good, fail) == 0);
        char[4096] state_path = void;
        int fd = open(zname(state_path, "openwatt.state"), O_RDONLY, 0);
        char[64] state = void;
        assert(fd >= 0);
        auto n = read(fd, state.ptr, state.length);
        close(fd);
        assert(n > 0 && state[0 .. n] == "good=1\nlimit=2\nfail=1\n");
        assert(write_next(2) == 0 && launch_slot(good, fail) == 2);

        // Slot 2 staged slot 3 during probation, then failed its final attempt.
        assert(write_next(3) == 0);
        char[4096] buf = void;
        const(char)* tmp = zname(buf, "openwatt.state.tmp");
        assert(mkdir(tmp, mode_0755) == 0);
        assert(!promote(2, good, fail) && good == 1 && fail == 1);
        assert(read_next(pending) && pending == 3);
        assert(rmdir(tmp) == 0);
        sync_faults = 2;
        assert(!promote(2, good, fail));
        assert(read_state(good, fail, &g_max_fail) && good == 1 && fail == 1);
        assert(read_next(pending) && pending == 3);
        record_failure(good, fail);

        // Restart before selecting the next child, then again after rollback.
        g_max_fail = default_max_fail;
        assert(read_state(good, fail, &g_max_fail) && good == 1 && fail == 2);
        assert(launch_slot(good, fail) == 1 && fail == 0);
        assert(read_next(pending) && !pending);
        assert(read_state(good, fail, &g_max_fail) && good == 1 && launch_slot(good, fail) == 1);

        // If even the failure count cannot be written, withdraw the replacement before restart.
        assert(write_next(3) == 0 && mkdir(tmp, mode_0755) == 0);
        fail = 1;
        record_failure(good, fail);
        assert(rmdir(tmp) == 0 && read_next(pending) && !pending);
        assert(read_state(good, fail, &g_max_fail) && launch_slot(good, fail) == 1);

        assert(write_next(3) == 0);
        assert(promote(2, good, fail) && good == 2);
        assert(read_state(good, fail, &g_max_fail) && good == 2 && fail == 0);
        assert(launch_slot(good, fail) == 3 && read_next(pending) && pending == 3);
        sync_faults = 0b100; // only the recovery file cleanup sync fails
        assert(promote(3, good, fail));
        assert(!sync_faults && read_state(good, fail) && good == 3);
        assert(launch_slot(good, fail) == 3 && read_next(pending) && !pending);
    });

    with_test_install({
        int good = 1, fail = 1, pending;
        g_max_fail = 2;
        assert(persist_state(good, fail) == 0 && write_next(3) == 0);
        // The new state is visible. Both restoration and the failure write fail before rename.
        sync_faults = 0b10;
        write_faults = 0b1100;
        assert(!promote(2, good, fail));
        record_failure(good, fail);
        assert(!write_faults && !sync_faults && read_next(pending) && !pending);
        char[4096] buf = void;
        int fd = open(zname(buf, "openwatt.state"), O_RDONLY, 0);
        char[64] state = void;
        assert(fd >= 0);
        auto n = read(fd, state.ptr, state.length);
        close(fd);
        assert(n > 0 && parse_field(state[0 .. n], "good=") == 2);
        assert(read_state(good, fail, &g_max_fail) && good == 1 && launch_slot(good, fail) == 1);
        assert(persist_state(good, 0) == 0);
        assert(read_state(good, fail) && good == 1 && !fail);
    });

    with_test_install({
        int good = 1, fail = 1, pending;
        g_max_fail = 2;
        enum saved = "good=1\nlimit=2\nfail=1\n";
        assert(write_slot_file("openwatt.rollback", saved) == 0);
        assert(write_next(3) == 0);
        assert(write_slot_file("openwatt.state", "good=1\nlimit=2\nfail=") == 0);
        int check_good, check_fail;
        assert(!read_state(check_good, check_fail));
        sync_faults = 0b10;
        record_failure(good, fail);
        assert(!sync_faults && fail == 2 && read_next(pending) && pending == 3);

        // Power loss restores the unlinked backup before the next launch decision.
        assert(write_slot_file("openwatt.rollback", saved) == 0);
        g_max_fail = default_max_fail;
        assert(read_state(good, fail, &g_max_fail) && good == 1 && fail == 2 && g_max_fail == 2);
        assert(launch_slot(good, fail) == 1 && read_next(pending) && !pending);
    });

    with_test_install({
        int good, fail;
        g_max_fail = default_max_fail;
        enum saved = "good=1\nlimit=3\nfail=0\n";
        assert(write_slot_file("openwatt.rollback", saved) == 0);
        assert(write_next(2) == 0);
        sync_faults = 0b10;
        assert(test_child(0, true) == EndKind.clean && g_max_fail == 1 && !sync_faults);
        assert(write_slot_file("openwatt.rollback", saved) == 0);
        g_max_fail = default_max_fail;
        assert(read_state(good, fail, &g_max_fail) && good == 1 && !fail && g_max_fail == 1);
        assert(launch_slot(good, fail) == 2);
        record_failure(good, fail);
        assert(launch_slot(good, fail) == 1);
    });

    with_test_install({
        import driver.linux.system : ota_begin, ota_write, ota_end;
        int pending, fail;
        uint handle;
        char[4096] buf = void;
        const(char)* marker = zname(buf, "openwatt.next");
        assert(mkdir(marker, mode_0755) == 0);
        assert(launch_slot(1, fail) == 1 && ota_begin(64, handle) != 0);
        assert(rmdir(marker) == 0);
        static foreach (bad; ["", "2", "2\nx"])
        {
            assert(write_slot_file("openwatt.next", bad) == 0);
            assert(launch_slot(1, fail) == 1 && read_next(pending) && !pending);
        }
        ubyte[64] header = void;
        int fd = open("/proc/self/exe", O_RDONLY, 0);
        assert(fd >= 0 && read(fd, header.ptr, header.length) == header.length);
        close(fd);
        assert(ota_begin(header.length, handle) == 0 && ota_write(handle, header) == 0);
        assert(ota_end(handle) == 0 && read_next(pending) && pending == handle);
    });

    with_test_install({
        int good = 1, fail;
        g_max_fail = default_max_fail;
        assert(persist_state(good, fail) == 0);
        assert(test_child(0, true) == EndKind.clean && g_max_fail == 1);
        assert(write_next(2) == 0);
        g_max_fail = default_max_fail;
        assert(read_state(good, fail, &g_max_fail) && g_max_fail == 1);
        assert(launch_slot(good, fail) == 2);
        assert(test_child(1, false) == EndKind.failed);
        record_failure(good, fail);
        assert(launch_slot(good, fail) == 1);
        assert(test_child(exit_restart, false) == EndKind.restart);
        assert(test_child(-1, false) == EndKind.failed);
    });

    int[2] fds;
    assert(pipe(fds.ptr) == 0);
    scope(exit) close(fds[0]);
    assert(fcntl(fds[0], F_SETFL, O_NONBLOCK) >= 0);
    g_watchdog_ms = 0;
    char[256] line = void;
    size_t len;
    assert(watch_child(fds[0], line, len, 1, 0) == Watchdog.timeout);
    assert(write(fds[1], "h\n".ptr, 2) == 2);
    assert(watch_child(fds[0], line, len, 1, 0) == Watchdog.heartbeat);
    assert(write(fds[1], "h\n".ptr, 2) == 2);
    close(fds[1]);
    assert(watch_child(fds[0], line, len, 1, 0) == Watchdog.closed);
    assert(watch_child(fds[0], line, len, 1, 0) == Watchdog.closed);
}
