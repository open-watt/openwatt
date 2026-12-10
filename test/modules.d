// Run from the repository root as `dmd -run test/modules.d [make args]`. Checks module resolution.
module modules;

import std.algorithm : canFind, findSplitAfter, startsWith;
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

    expect("default", [], ["mqtt", "tcp", "shell", "full"], ["i2c", "spi", "wpan", "sfp"]);
    expect("unittest peripherals", ["CONFIG=unittest"], ["i2c", "spi", "wpan", "sfp"]);
    expect("driver by WITH", ["WITH=i2c"], ["i2c"], ["pcf85063"]);
    expect("board circuitry by WITH", ["PLATFORM=esp32-s3", "OS=freertos", "WITH=pcf85063"], ["pcf85063", "i2c"]);
    expect("deal-breaker missing", ["WITH=pcf85063"], [], [], "i2c is not in the set: needed by pcf85063 (WITH)");
    expect("deal-breaker never pulled", ["PLATFORM=esp32-p4", "OS=freertos", "MODULES=wifi_sta"], [], [], "wifi_radio is not in the set: needed by wifi_sta (MODULES)");
    expect("board circuitry", ["BOARD=waveshare-esp32-s3-rs485-can", "OS=freertos"], ["pcf85063", "ble", "gpio"], ["power_regulator"]);
    expect("host drivers", ["OS=linux", "ARCH=x86_64"], ["gpio", "ble", "can"], ["power_regulator", "pcf85063"]);
    expect("no radio, no ble", ["PLATFORM=esp32-s2", "OS=freertos"], ["gpio", "can"], ["ble", "tesla_vehicle"]);
    expect("group", ["MODULES=ip"], ["ip", "inet", "udp", "tcp"], ["inet6"]);
    expect("modules from env", ["env:MODULES=l2"], [], [], "MODULES is read from the command line only");
    expect("closure", ["MODULES=mqtt"], ["mqtt", "tcp", "profile", "ip_stack"], ["http_server", "inet", "shell"], null,
           "module tcp adapts to inet or inet6 and none is selected; it does nothing");
    expect("carried", ["MODULES=mqtt inet"], ["tcp", "ip_stack"]);
    if (explain("MODULES=mqtt inet").err.canFind("carrier"))
        failures ~= "carried: warned although inet carries tcp";
    expect("ether carrier", ["MODULES=rdp ethernet"], ["udp"], ["inet", "ip_stack"]);
    if (!explain("MODULES=mqtt inet").modules.get("ip_stack", "").canFind("ip_stack <- inet (MODULES)"))
        failures ~= "chain: ip_stack is not explained through inet";
    expect("set", ["MODULES=l2 ip dhcp_client"], ["bridge", "udp", "dhcp_client"], ["inet6", "ip_forward", "modbus"]);
    expect("group member removed", ["MODULES=ip", "WITHOUT=tcp"], [], [], "WITHOUT=tcp: required by ip (MODULES)");
    expect("weak require", ["MODULES=gateway", "WITHOUT=inet6"], ["ip_forward", "dhcp_server"], ["ipv6_ra"]);
    expect("weak require taken", ["MODULES=gateway ipv6"], ["ipv6_ra"]);
    expect("removed chip", ["PLATFORM=bk7231t", "OS=baremetal", "BAREMETAL_LIBC=x", "BAREMETAL_LIBM=x"], [], [], "PLATFORM=bk7231t is not a target");
    expect("with", ["MODULES=l2", "WITH=modbus", "WITHOUT=rdp"], ["modbus", "profile"], ["rdp"]);
    expect("without required", ["MODULES=mqtt", "WITHOUT=tcp"], [], [], "WITHOUT=tcp: required by mqtt (MODULES)");
    expect("unknown", ["WITH=ipp"], [], [], "unknown module 'ipp'; did you mean ip?");
    expect("pattern", ["MODULES=%"], [], [], "MODULES: '%' is not a module name");
    expect("partial pattern", ["MODULES=mq%"], [], [], "MODULES: 'mq%' is not a module name");
    expect("weak marker", ["MODULES=mqtt?"], [], [], "MODULES: 'mqtt?' is not a module name");
    expect("without pattern", ["WITHOUT=r%"], [], [], "WITHOUT: 'r%' is not a module name");
    expect("legacy tier", ["FEATURES=switch"], [], [], "FEATURES= was removed; use MODULES");
    expect("legacy flag", ["GATEWAY=1"], [], [], "GATEWAY= was removed; use WITH=gateway or WITHOUT=gateway");
    expect("legacy exclusion", ["PLATFORM_WITHOUT=wifi_radio"], [], [], "PLATFORM_WITHOUT= was removed");
    expect("board with dropped", ["BOARD=rb760igs", "WITHOUT=i2c"], [], ["sfp", "i2c"]);
    expect("tiny selects nothing", ["TINY=1"], ["ip_forward", "dhcp_server"]);
    expect("board list", ["BOARD=smartevse-v30", "OS=freertos"], ["smartevse", "http_server", "tcp", "wifi_sta", "dhcp_client", "spi", "fs", "spiffs"], ["littlefs", "shell", "ecdsa", "aes_gcm", "profile", "ethernet", "wpan", "i2c", "http_client", "ip_forward", "modbus"]);
    expect("board application replaced", ["BOARD=smartevse-v30", "OS=freertos", "MODULES=l2"], ["bridge", "smartevse", "spi", "spiffs"], ["http_server", "i2c"]);
    expect("board list adjusted", ["BOARD=smartevse-v30", "OS=freertos", "WITH=i2c", "WITHOUT=web"], ["smartevse", "i2c", "tcp"], ["http_server", "web"]);
    expect("board hardware", ["BOARD=rb760igs"], ["sfp", "i2c", "ethernet"], ["spi", "wpan"]);
    expect("platform list", ["PLATFORM=bk7231n", "OS=baremetal", "BAREMETAL_LIBC=x", "BAREMETAL_LIBM=x"], ["dhcp_client", "dhcp_server", "wifi_ap", "bridge", "sync"], ["i2c", "spi", "wpan", "ethernet", "ecdsa", "profile", "shell", "tcp"]);
    expect("small part", ["PLATFORM=esp32-c2", "OS=freertos"], ["dhcp_client", "mqtt"], ["ip_forward", "dhcp_server", "ipv6_ra"]);
    expect("crypto removed", ["WITHOUT=aes_gcm"], ["ble", "ecdsa", "tls"], ["aes_gcm", "tesla_vehicle"]);
    expect("tesla with ble", ["PLATFORM=esp32-s3", "OS=freertos"], ["tesla_vehicle", "aes_gcm", "ecdsa", "crypto"]);
    expect("tesla without ble", ["PLATFORM=esp32-s2", "OS=freertos"], ["aes_gcm", "ecdsa", "tls"], ["tesla_vehicle", "ble"]);
    expect("tesla needs ble", ["PLATFORM=esp32-s2", "OS=freertos", "WITH=tesla_vehicle"], [], [], "ble is not in the set: needed by tesla_vehicle (WITH)");
    expect("gateway without inet6", ["MODULES=gateway"], ["ip_forward", "dhcp_server"], ["ipv6_ra", "inet6"]);
    expect("optional brings along", ["MODULES=endpoint"], ["mqtt", "tcp", "profile", "ip_stack", "http_client", "ezsp"], ["ip_forward"]);
    expect("drivers kept", ["MODULES=l2"], ["bridge", "serial", "ble"], ["full", "tls"]);
    expect("router", ["MODULES=router"], ["switch", "node", "bridge", "inet", "inet6", "ip_forward", "dhcp_client", "dhcp_server", "ipv6_ra"], ["mqtt"]);
    expect("platform list fixed", ["PLATFORM_MODULES=serial"], [], [], "PLATFORM_MODULES is set by platform.mk and board.mk");
    expect("application list fixed", ["env:APP_MODULES=l2"], [], [], "APP_MODULES is set by platform.mk and board.mk");
    expect("default pruned", ["BOARD=smartevse-v30", "OS=freertos", "WITHOUT=http_server"], ["tcp", "dhcp_client", "rdp"], ["web", "websocket", "api", "ota"]);
    expect("default pruned deep", ["WITHOUT=ip_stack"], ["ip_forward", "bridge"], ["dhcp_server", "gateway", "full", "tcp", "mqtt"]);
    expect("default pruned node", ["PLATFORM=bk7231n", "OS=baremetal", "BAREMETAL_LIBC=x", "BAREMETAL_LIBM=x", "WITHOUT=udp"], ["bridge", "sync", "dhcp_client"], ["rdp", "node"]);
    expect("named not pruned", ["WITH=websocket", "WITHOUT=http_server"], [], [], "WITHOUT=http_server: required by websocket (WITH)");
    expect("group removed", ["WITHOUT=gateway"], ["endpoint", "mqtt", "tcp"], ["full", "gateway", "ip_forward", "dhcp_server"]);
    expect("board phy", ["BOARD=wt99p4c5-s1", "OS=freertos"], ["ethernet"], ["wpan", "wifi_radio"]);
    expect("driver group", ["PLATFORM=esp32-s3", "OS=freertos"], ["wifi", "wifi_radio", "wifi_sta", "wifi_ap"]);
    expect("driver members", ["OS=windows", "ARCH=x86_64"], ["wifi_sta", "ble"], ["wifi_ap", "gpio"]);
    expect("dev kit inventory", ["BOARD=smartevse-v30", "OS=freertos", "WITH=i2c"], ["i2c", "smartevse"]);
    expect("tls alone", ["MODULES=tls inet"], ["tls", "ecdsa", "tcp"], ["aes_gcm"]);
    expect("no EC backend", ["PLATFORM=stm32h7", "OS=baremetal"], ["aes_gcm", "tcp", "full"], ["ecdsa", "tls"]);
    expect("EC by WITH", ["PLATFORM=stm32h7", "WITH=tls"], ["tls", "ecdsa"]);
    expect("EC by MODULES", ["PLATFORM=stm32h7", "MODULES=tls inet"], ["tls", "ecdsa"]);
    expect("EC with mbedTLS", ["PLATFORM=esp32-s3", "OS=freertos"], ["ecdsa", "tls", "tesla_vehicle"]);
    expect("no mbedTLS", ["OS=linux", "ARCH=x86_64", "USE_MBEDTLS=0"], ["aes_gcm", "ble", "mqtt"], ["ecdsa", "tls", "tesla_vehicle"]);
    expect("S3 no mbedTLS", ["PLATFORM=esp32-s3", "OS=freertos", "USE_MBEDTLS=0"], ["aes_gcm"], ["ecdsa", "tls", "tesla_vehicle"]);
    expect("Windows CNG", ["OS=windows", "ARCH=x86_64"], ["ecdsa", "tls"]);
    expect("padded USE_MBEDTLS", ["OS=linux", "ARCH=x86_64", "USE_MBEDTLS=1 "], ["aes_gcm"], ["ecdsa", "tls"]);
    expect("EC exclusion fixed", ["PLATFORM=stm32h7", "OS=baremetal", "MOD_WITHOUT="], ["aes_gcm"], ["ecdsa", "tls"]);
    expect("MT7621 forced mbedTLS", ["PLATFORM=mt7621", "OS=baremetal", "USE_MBEDTLS=1"], [], [], "USE_MBEDTLS=1: the urt port links no mbedTLS off Linux");
    expect("STM32 forced mbedTLS", ["PLATFORM=stm32h7", "USE_MBEDTLS=1"], [], [], "USE_MBEDTLS=1: the urt port links no mbedTLS");
    expect("optional cycle", ["MOD_REQ_shell=sync", "MOD_REQ_sync=shell"], ["shell", "sync", "full"]);
    expect("optional cycle barred", ["MOD_REQ_shell=sync", "MOD_REQ_sync=shell", "WITHOUT=sync"], ["mqtt"], ["shell", "sync"]);
    expect("named cycle", ["MOD_REQ_shell=sync", "MOD_REQ_sync=shell", "MODULES=shell"], ["shell", "sync"]);
    expect("pruned cycle", ["MOD_REQ_full=endpoint gateway crypto shell", "MOD_REQ_shell=sync", "MOD_REQ_sync=shell profile", "WITHOUT=profile"], ["tcp", "endpoint"], ["shell", "sync", "full"]);
    expect("tls with crypto", ["MODULES=tls crypto"], ["tls", "ecdsa", "aes_gcm", "tcp"]);
    expect("crypto defaulted", ["PLATFORM=esp32-c3", "OS=freertos"], ["fs", "ecdsa", "aes_gcm", "tls"]);
    expect("inventory opt-in", ["PLATFORM=bk7231n", "OS=baremetal", "BAREMETAL_LIBC=x", "BAREMETAL_LIBM=x", "WITH=i2c"], ["i2c", "wifi_ap", "bridge"]);
    expect("board driver", ["BOARD=smartevse-v30", "OS=freertos", "WITHOUT=spi"], ["http_server"], ["smartevse", "spi"]);
    expect("posix fs", ["PLATFORM=routeros"], ["fs", "hostfs"], ["littlefs"]);
    expect("rp2350 full", ["PLATFORM=rp2350", "OS=baremetal"], ["tcp", "http_client", "aes_gcm"], ["fs", "http_files", "ecdsa", "tls"]);
    expect("tuya fs", ["PLATFORM=bk7231n", "OS=baremetal", "BAREMETAL_LIBC=x", "BAREMETAL_LIBM=x", "BK_TUYA_UF_LIB=x"], ["fs", "tuya_uf"]);
    expect("tuya fs without archive", ["PLATFORM=bk7231n", "OS=baremetal", "BAREMETAL_LIBC=x", "BAREMETAL_LIBM=x"], [], ["fs", "tuya_uf"]);
    expect("tuya fs needs archive", ["PLATFORM=bk7231n", "OS=baremetal", "BAREMETAL_LIBC=x", "BAREMETAL_LIBM=x", "WITH=tuya_uf"], [], [], "tuya_uf links Tuya's UF library; give its archive with BK_TUYA_UF_LIB");
    expect("fs swapped", ["PLATFORM=bk7231n", "OS=baremetal", "BAREMETAL_LIBC=x", "BAREMETAL_LIBM=x", "BK_TUYA_UF_LIB=x", "WITHOUT=tuya_uf", "WITH=littlefs"], ["fs", "littlefs"], ["tuya_uf"]);
    expect("one IDF backend", ["PLATFORM=esp32-s3", "OS=freertos", "WITH=spiffs"], [], [], "littlefs spiffs: ESP-IDF links one filesystem backend; leave out the platform's with WITHOUT=littlefs");
    expect("one IDF backend on a board", ["BOARD=smartevse-v30", "OS=freertos", "WITH=littlefs"], [], [], "ESP-IDF links one filesystem backend; leave out the platform's with WITHOUT=spiffs");
    expect("IDF backend swapped", ["PLATFORM=esp32-s3", "OS=freertos", "WITHOUT=littlefs", "WITH=spiffs"], ["fs", "spiffs"], ["littlefs"]);
    expect("esp fs", ["PLATFORM=esp32-c3", "OS=freertos"], ["fs", "littlefs", "http_files"], ["spiffs", "hostfs"]);
    expect("unittest littlefs", ["OS=linux", "ARCH=x86_64", "CONFIG=unittest"], ["hostfs", "littlefs"]);
    expect("windows unittest fs", ["OS=windows", "ARCH=x86_64", "CONFIG=unittest"], ["hostfs"], ["littlefs"]);
    expect("files need a filesystem", ["PLATFORM=stm32h7", "OS=baremetal", "WITH=http_files"], [], [], "fs is not in the set: needed by http_files (WITH)");
    expect("unittest ethernet", ["PLATFORM=esp32-h2", "OS=freertos", "CONFIG=unittest"], ["ethernet", "i2c", "sfp"]);
    expect("group pruned", ["PLATFORM=bk7231n", "OS=baremetal", "BAREMETAL_LIBC=x", "BAREMETAL_LIBM=x", "WITHOUT=l2"], ["pcap", "sync", "rdp"], ["l2", "node", "bridge", "vlan"]);
    expect("legacy board removal", ["BOARD_WITHOUT=ecdsa"], [], [], "BOARD_WITHOUT= was removed; a board.mk edits PLATFORM_MODULES");
    expect("urt module", ["MODULES=l2 ecdsa"], ["ecdsa"], ["aes_gcm"]);
    expect("tesla without http", ["MODULES=tesla_vehicle"], ["tesla_vehicle", "aes_gcm", "ecdsa"], ["http_client"]);

    if (failures.length)
    {
        stderr.writeln(failures.join("\n"));
        return 1;
    }
    writeln("modules: closure, carriers, chains, groups, deal-breakers, optional requires, board lists, WITH/WITHOUT, errors and removed legacy flags all correct");
    return 0;
}

Explain explain(string[] args...)
{
    string[string] env;
    string[] vars;
    foreach (a; args)
    {
        if (a.startsWith("env:"))
            env[a[4 .. $].split("=")[0]] = a[4 .. $].findSplitAfter("=")[1];
        else
            vars ~= a;
    }
    auto p = pipeProcess(make ~ vars ~ "explain-modules", Redirect.stdout | Redirect.stderr, env);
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
