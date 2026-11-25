// Run from the repository root as `dmd -run test/modules.d [make args]`. Checks module resolution.
module modules;

import std.algorithm : canFind, startsWith;
import std.array : join, split;
import std.process;
import std.stdio;
import std.string : splitLines, strip;

string[] make;
string[] failures;

struct Explain
{
    int status;
    string[string] modules;
    string builds;
    string err;
}

int main(string[] args)
{
    make = [environment.get("MAKE", "make"), "--no-print-directory", "-s"] ~ args[1 .. $];

    expect("default", [], ["full", "mqtt", "tcp", "shell"], [], ["FEATURES=full", "HEADLESS=0"]);
    expect("closure", ["MODULES=mqtt"], ["mqtt", "tcp", "profile"], ["http_server", "inet"], ["FEATURES=full", "HEADLESS=1"], null,
           "module tcp adapts to inet or inet6 and none is selected; until the code is boxed per module, what it does follows FEATURES=full");
    expect("carried", ["MODULES=mqtt inet"], ["tcp", "ip_stack"]);
    if (explain("MODULES=mqtt inet").err.canFind("carrier"))
        failures ~= "carried: warned although inet carries tcp";
    expect("ether carrier", ["MODULES=rdp ethernet"], ["udp"], ["inet"], ["FEATURES=switch"]);
    if (!explain("MODULES=mqtt inet").modules.get("ip_stack", "").canFind("ip_stack <- inet (MODULES)"))
        failures ~= "chain: ip_stack is not explained through inet";
    expect("tier", ["MODULES=l2 ip dhcp_client"], ["bridge", "udp"], ["inet6", "ip_forward"], ["FEATURES=switch-ip", "IPV6=0", "GATEWAY=0"]);
    expect("umbrella drops", ["MODULES=ip", "WITHOUT=tcp"], ["inet", "udp"], ["ip", "tcp"]);
    expect("weak require", ["MODULES=gateway", "WITHOUT=inet6"], ["ip_forward", "dhcp_server"], ["ipv6_ra"]);
    expect("weak require taken", ["MODULES=gateway ipv6"], ["ipv6_ra"]);
    expect("with", ["WITH=sfp", "WITHOUT=rdp"], ["sfp"], ["rdp"], ["SFP=1", "RDP=0"]);
    expect("without required", ["MODULES=mqtt", "WITHOUT=tcp"], [], [], [], "WITHOUT=tcp: required by mqtt (MODULES)");
    expect("unknown", ["WITH=ipp"], [], [], [], "unknown module 'ipp'; did you mean ip?");
    expect("pattern", ["MODULES=%"], [], [], [], "MODULES: '%' is not a module name");
    expect("partial pattern", ["MODULES=mq%"], [], [], [], "MODULES: 'mq%' is not a module name");
    expect("weak marker", ["MODULES=mqtt?"], [], [], [], "MODULES: 'mqtt?' is not a module name");
    expect("without pattern", ["WITHOUT=r%"], [], [], [], "WITHOUT: 'r%' is not a module name");
    expect("legacy", ["FEATURES=switch-http", "MODBUS=0", "TINY=1"], ["http_server"], ["modbus", "ip_forward"],
           ["FEATURES=switch-http", "MODBUS=0", "GATEWAY=0"]);
    expect("legacy with", ["FEATURES=switch", "WITH=mqtt"], ["mqtt"], [], ["FEATURES=full"]);
    expect("legacy conflict", ["FEATURES=switch", "MODULES=l2"], [], [], [], "MODULES replaces FEATURES");

    if (failures.length)
    {
        stderr.writeln(failures.join("\n"));
        return 1;
    }
    writeln("modules: closure, carriers, chains, tiers, umbrellas, weak requires, WITH/WITHOUT, errors and legacy shims all correct");
    return 0;
}

Explain explain(string[] args...)
{
    auto p = pipeProcess(make ~ args ~ "explain-modules", Redirect.stdout | Redirect.stderr);
    string err;
    string[] lines;
    foreach (line; p.stdout.byLineCopy)
        lines ~= line.strip;
    foreach (line; p.stderr.byLineCopy)
        err ~= line ~ "\n";
    Explain e = { status: wait(p.pid), err: err };
    foreach (line; lines)
    {
        if (line.startsWith("builds as"))
            e.builds = line;
        else if (line.length)
            e.modules[line.split[0]] = line;
    }
    return e;
}

string tail(string s) => s.strip[s.strip.length > 300 ? $ - 300 : 0 .. $];

void expect(string step, string[] args, string[] has, string[] lacks = null, string[] builds = null, string error = null, string warns = null)
{
    auto e = explain(args);
    if (error)
    {
        if (e.status == 0 || !e.err.canFind(error))
            failures ~= step ~ ": expected an error containing '" ~ error ~ "', got " ~ tail(e.err);
        return;
    }
    if (e.status != 0)
    {
        failures ~= step ~ ": make failed: " ~ tail(e.err);
        return;
    }
    foreach (m; has)
        if (m !in e.modules)
            failures ~= step ~ ": " ~ m ~ " missing";
    foreach (m; lacks)
        if (auto line = m in e.modules)
            failures ~= step ~ ": " ~ m ~ " present: " ~ *line;
    foreach (b; builds)
        if (!e.builds.split.canFind(b))
            failures ~= step ~ ": not built as " ~ b ~ ": " ~ e.builds;
    if (warns && !e.err.canFind(warns))
        failures ~= step ~ ": expected a warning containing '" ~ warns ~ "': " ~ tail(e.err);
}
