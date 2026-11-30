// Run from the repository root as `dmd -run test/build_stamps.d [make args]`. Builds with a stub compiler.
module build_stamps;

import core.time : seconds;
import std.algorithm : canFind, filter, map;
import std.datetime.systime : Clock;
import std.array : array, join;
import std.conv : octal, to;
import std.file;
import std.path;
import std.process;
import std.random : uniform;
import std.regex : matchFirst;
import std.stdio;
import std.string : splitLines, strip;

string[] make;
string[] failures;
string scratch, log_path, stub;
bool dry_run_ok;

int main(string[] args)
{
    string root = getcwd();
    mkdirRecurse(buildPath(root, "obj"));
    scratch = buildPath(root, "obj", "stamps-test-" ~ thisProcessID.to!string ~ "-" ~ uniform(0, 1 << 30).to!string);
    mkdir(scratch);
    scope (exit) rmdirRecurse(scratch);
    string rel = posix(relativePath(scratch, root));
    log_path = buildPath(scratch, "compiles.log");
    stub = buildPath(scratch, "stub-dc.sh");
    std.file.write(stub, "#!/bin/sh\nfor a in \"$@\"; do case \"$a\" in -of*) out=\"${a#-of}\";; esac; done\n"
        ~ "[ -n \"$out\" ] || exit 0\n"
        ~ "echo x >> \"" ~ posix(log_path) ~ "\"; mkdir -p \"$(dirname \"$out\")\"; touch \"$out\"\n"
        ~ "[ -z \"$STUB_FAIL\" ]\n");
    version (Posix)
        setAttributes(stub, octal!755);
    string probe = buildPath(root, "src", "manager", "zz_stamps_probe.d");
    scope (exit) if (probe.exists) std.file.remove(probe);
    make = [environment.get("MAKE", "make"), "--no-print-directory", "DC=" ~ posix(stub), "BINSTATS=true",
            "OBJDIR=" ~ rel ~ "/obj", "TARGETDIR=" ~ rel ~ "/bin"] ~ args[1 .. $];
    string version_ = execute([make[0], "--version"]).output;
    // Native Windows make 3.81 runs no piped $(shell) under -n, so its dry run sees no sources at all.
    dry_run_ok = !(version_.canFind("3.81") && version_.canFind("mingw32"));
    if (!dry_run_ok)
        writeln("skipping make -n checks: native Windows make 3.81 drops $(shell) output under -n");

    build("cold", [], 1);
    warm("warm");
    build("no-op", [], 0);
    concurrent("concurrent warm");
    if (compiles() != 1)
        failures ~= "concurrent warm: " ~ (compiles() - 1).to!string ~ " compiles, expected 0";
    build("flag change", ["FEATURES=switch"], 1);
    warm("flags warm", "FEATURES=switch");
    concurrent("concurrent flag change");
    warm("after concurrent flag change");
    std.file.write(probe, "module manager.zz_stamps_probe;\n");
    build("source added", [], 1);
    std.file.remove(probe);
    build("source deleted", [], 1);
    warm("after delete");
    enum quoted = `DFLAGS=-J"two  spaces"`, requoted = `DFLAGS=-J"two spaces"`;
    build("quoted flags", [quoted], 1);
    warm("quoted flags warm", quoted);
    stale("quoted whitespace change", requoted);
    build("quoted whitespace change", [requoted], 1);
    enum hashes = `DFLAGS=-J"a\#b" -J"c\\#d" -J"e#f$$g"`;
    build("backslash before hash", [hashes], 1);
    warm("backslash before hash warm", hashes);
    build("restore", [], 1);
    backdate();
    if (run(["FEATURES=switch"], ["STUB_FAIL": "1"]).status == 0)
        failures ~= "failed build: make succeeded with a failing compiler";
    stale("after a failed build that replaced the target");
    build("after a failed build", [], 1);
    warm("after recovery");
    std.file.write(probe, "module manager.zz_stamps_probe;\n");
    build("probe added", [], 1);
    backdate();
    std.file.write(probe, "module manager.zz_stamps_probe;\n\n");
    if (run([], ["STUB_FAIL": "1"]).status == 0)
        failures ~= "failed edit: make succeeded with a failing compiler";
    stale("after a failed build under unchanged flags");
    std.file.remove(probe);
    build("probe removed", [], 1);
    string odd = buildPath(root, "src", "manager", "zz_stamps#$probe.d");
    scope (exit) if (odd.exists) std.file.remove(odd);
    std.file.write(odd, "module manager.zz_stamps_odd;\n");
    build("source named with # and $", [], 1);
    warm("source named with # and $ warm");
    std.file.remove(odd);
    build("odd source removed", [], 1);

    if (failures.length)
    {
        stderr.writeln(failures.join("\n"));
        return 1;
    }
    writeln("stamps: cold, warm -q/-n, concurrent, flag change, quoted whitespace, source add/delete and failed builds all correct");
    return 0;
}

string posix(string path) => path.map!(c => c == '\\' ? '/' : c).to!string;

size_t compiles() => log_path.exists ? readText(log_path).splitLines.length : 0;

auto run(string[] args, string[string] env = null) => execute(make ~ args, env);

string tail(string s, size_t n = 400) => s.strip[s.strip.length > n ? $ - n : 0 .. $];

void stale(string step, string[] args...)
{
    if (run("-q" ~ args).status == 0)
        failures ~= step ~ ": make -q reports a stale tree current";
}

void build(string step, string[] args, size_t expect)
{
    size_t before = compiles();
    auto result = run(args);
    if (result.status != 0)
        failures ~= step ~ ": make failed: " ~ tail(result.output);
    else if (compiles() - before != expect)
        failures ~= step ~ ": " ~ (compiles() - before).to!string ~ " compiles, expected " ~ expect.to!string;
}

// Older than any edit that follows, whatever the make's mtime resolution.
void backdate()
{
    auto past = Clock.currTime - 10.seconds;
    foreach (e; dirEntries(buildPath(scratch, "bin"), SpanMode.depth))
        if (e.isFile)
            setTimes(e.name, past, past);
}

long[string] obj_stamps()
{
    long[string] stamps;
    foreach (e; dirEntries(buildPath(scratch, "obj"), SpanMode.shallow))
        if (e.isFile)
            stamps[e.name] = e.timeLastModified.stdTime;
    return stamps;
}

void warm(string step, string[] args...)
{
    auto stamps = obj_stamps();
    if (run("-q" ~ args).status != 0)
        failures ~= step ~ ": make -q reports a warm tree out of date";
    if (dry_run_ok)
    {
        string dry = execute(make ~ "-n" ~ args, null, Config.stderrPassThrough).output;
        if (dry.canFind(posix(stub)) || dry.canFind("mktemp"))
            failures ~= step ~ ": make -n rehearses work on a warm tree:\n" ~ tail(dry);
    }
    foreach (name, time; stamps)
        if (timeLastModified(name).stdTime != time)
            failures ~= step ~ ": a query or dry run touched a stamp";
}

void concurrent(string step, string[] args...)
{
    Pid[] pids;
    string[] logs;
    foreach (i; 0 .. 4)
    {
        logs ~= buildPath(scratch, "concurrent" ~ i.to!string ~ ".log");
        auto f = File(logs[$ - 1], "w");
        pids ~= spawnProcess(make ~ args, stdin, f, f);
    }
    foreach (i, pid; pids)
        if (wait(pid) != 0)
            failures ~= step ~ ": concurrent build failed:\n" ~ tail(readText(logs[i]));
    auto leftovers = obj_stamps().keys.map!baseName.filter!(n => !n.matchFirst(`\.(stamp|rsp)\.`).empty).array;
    if (leftovers.length)
        failures ~= step ~ ": temporary stamps left behind: " ~ leftovers.to!string;
}
