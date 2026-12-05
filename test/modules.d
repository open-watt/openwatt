// Run from the repository root as `dmd -run test/modules.d [make args]`. Checks module resolution.
module modules;

import std.algorithm : canFind;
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
    string err;
}

int main(string[] args)
{
    make = [environment.get("MAKE", "make"), "--no-print-directory", "-s"] ~ args[1 .. $];

    expect("default", [], ["mqtt", "tcp", "shell"], ["full"]);
    expect("closure", ["MODULES=mqtt"], ["mqtt", "tcp", "profile", "ip_stack"], ["http_server", "inet", "shell"], null,
           "module tcp adapts to inet or inet6 and none is selected; it does nothing");
    expect("carried", ["MODULES=mqtt inet"], ["tcp", "ip_stack"]);
    if (explain("MODULES=mqtt inet").err.canFind("carrier"))
        failures ~= "carried: warned although inet carries tcp";
    expect("ether carrier", ["MODULES=rdp ethernet"], ["udp"], ["inet", "ip_stack"]);
    if (!explain("MODULES=mqtt inet").modules.get("ip_stack", "").canFind("ip_stack <- inet (MODULES)"))
        failures ~= "chain: ip_stack is not explained through inet";
    expect("set", ["MODULES=l2 ip dhcp_client"], ["bridge", "udp", "dhcp_client"], ["inet6", "ip_forward", "modbus"]);
    expect("umbrella drops", ["MODULES=ip", "WITHOUT=tcp"], ["inet", "udp"], ["ip", "tcp"]);
    expect("weak require", ["MODULES=gateway", "WITHOUT=inet6"], ["ip_forward", "dhcp_server"], ["ipv6_ra"]);
    expect("weak require taken", ["MODULES=gateway ipv6"], ["ipv6_ra"]);
    expect("with", ["WITH=sfp", "WITHOUT=rdp"], ["sfp"], ["rdp"]);
    expect("without required", ["MODULES=mqtt", "WITHOUT=tcp"], [], [], "WITHOUT=tcp: required by mqtt (MODULES)");
    expect("unknown", ["WITH=ipp"], [], [], "unknown module 'ipp'; did you mean ip?");
    expect("pattern", ["MODULES=%"], [], [], "MODULES: '%' is not a module name");
    expect("partial pattern", ["MODULES=mq%"], [], [], "MODULES: 'mq%' is not a module name");
    expect("weak marker", ["MODULES=mqtt?"], [], [], "MODULES: 'mqtt?' is not a module name");
    expect("without pattern", ["WITHOUT=r%"], [], [], "WITHOUT: 'r%' is not a module name");
    expect("legacy tier", ["FEATURES=switch"], [], [], "FEATURES= was removed; use MODULES");
    expect("legacy flag", ["GATEWAY=1"], [], [], "GATEWAY= was removed; use WITH=gateway or WITHOUT=gateway");
    expect("default pattern", ["DEFAULT_MODULES=wifi_%"], [], [], "DEFAULT_MODULES: 'wifi_%' is not a module name");
    expect("board with ignored", ["MODULES=l2", "BOARD_WITH=wifi_ap"], ["bridge"], ["wifi_ap"]);
    expect("board with dropped", ["BOARD=rb760igs", "WITHOUT=i2c"], [], ["sfp", "i2c"]);
    expect("tiny selects nothing", ["TINY=1"], ["ip_forward", "dhcp_server"]);
    expect("board list", ["BOARD=smartevse-v30"], ["http_server", "tcp", "wifi_sta", "dhcp_client"], ["shell", "ecdsa", "http_client", "ip_forward", "modbus"]);
    expect("board with", ["BOARD=rb760igs"], ["sfp"]);
    expect("platform list", ["PLATFORM=bk7231n", "OS=baremetal", "BAREMETAL_LIBC=x", "BAREMETAL_LIBM=x"], ["dhcp_client", "dhcp_server", "wifi_ap", "bridge"], ["i2c", "shell", "tcp"]);
    expect("board removal skipped", ["BOARD_WITHOUT=aes_gcm"], ["ble", "http_client"], ["tesla_vehicle", "aes_gcm"]);
    expect("board removal named", ["BOARD_WITHOUT=aes_gcm", "WITH=tesla_vehicle"], [], [], "BOARD_WITHOUT=aes_gcm: required by tesla_vehicle (WITH)");
    expect("board removal overridden", ["BOARD_WITHOUT=ecdsa", "WITH=ecdsa"], ["ecdsa"]);
    expect("platform removal", ["PLATFORM_WITHOUT=fs aes_gcm", "MODULES=tesla_vehicle tls"], [], [], "PLATFORM_WITHOUT=aes_gcm: required by tesla_vehicle (MODULES)");
    version (Posix)
        expect("platform removal kept", ["USE_MBEDTLS=0", "PLATFORM_WITHOUT=", "WITH=aes_gcm"], [], [], "aes_gcm is not available on PLATFORM=");
    expect("platform removal named", ["PLATFORM_WITHOUT=aes_gcm", "WITH=aes_gcm"], [], [], "aes_gcm is not available on PLATFORM=");
    expect("board removal pattern", ["BOARD_WITHOUT=ecdsa?"], [], [], "BOARD_WITHOUT: 'ecdsa?' is not a module name");
    expect("urt module", ["MODULES=l2 ecdsa"], ["ecdsa"], ["fs", "aes_gcm"]);
    expect("tesla without http", ["MODULES=tesla_vehicle"], ["tesla_vehicle", "aes_gcm", "ecdsa"], ["http_client"]);
    expect("ecdsa removed", ["BOARD_WITHOUT=ecdsa", "MODULES=tesla_vehicle tls"], [], [], "BOARD_WITHOUT=ecdsa: required by tesla_vehicle (MODULES)");

    if (failures.length)
    {
        stderr.writeln(failures.join("\n"));
        return 1;
    }
    writeln("modules: closure, carriers, chains, umbrellas, weak requires, platform and board removals, platform and board lists, WITH/WITHOUT, errors and removed legacy flags all correct");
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
        if (line.length)
            e.modules[line.split[0]] = line;
    return e;
}

string tail(string s) => s.strip[s.strip.length > 300 ? $ - 300 : 0 .. $];

void expect(string step, string[] args, string[] has, string[] lacks = null, string error = null, string warns = null)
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
    if (warns && !e.err.canFind(warns))
        failures ~= step ~ ": expected a warning containing '" ~ warns ~ "': " ~ tail(e.err);
}
