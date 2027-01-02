"""Compiles the real scan-result functions of the BL618, BL808 and BK7231 vendor drivers over fake vendor libraries."""
import re,subprocess,tempfile
U='third_party/urt/src/urt/driver/'
rd=lambda p:open(U+p).read()
def block(s,start,after=0):
    i=s.index(start,after);d=0;j=s.index('{',i)
    for k in range(j,len(s)):
        d+=(s[k]=='{')-(s[k]=='}')
        if not d:return s[i:k+1]+'\n'
W=rd('wifi.d');common='\n'.join(block(W,x) for x in('enum WifiAuth ','enum WifiBand ','enum WifiBandwidth ','struct WifiScanResult'))
bl6,bl8,bk=rd('bl618/wifi.d'),rd('bl808_m0/wifi.d'),rd('bk7231/wifi.d')
vendor=bk.rindex('size_t wifi_hw_scan_get_results')   # the one without BekenNative
auths=bk[bk.index('enum WifiAuth[7] scan_auths'):];auths=auths[:auths.index('];')+2]
auth=bk[bk.index('WifiAuth scan_auth(int'):];auth=auth[:auth.index(';')+1]
check='''
void check(string name, size_t expected, scope void delegate(size_t, ref WifiScanResult) row)
{
    WifiScanResult[40] rows;
    assert(wifi_hw_scan_get_results(0, null) == expected, name);
    if (expected > 2)
    {
        rows[2].channel = 99;
        assert(wifi_hw_scan_get_results(0, rows[0 .. 2]) == expected && rows[2].channel == 99, name);
    }
    rows[expected].channel = 98;
    assert(wifi_hw_scan_get_results(0, rows[0 .. expected]) == expected && rows[expected].channel == 98, name);
    foreach (i; 0 .. expected)
        row(i, rows[i]);
    rows[] = WifiScanResult.init;
    assert(wifi_hw_scan_get_results(0, rows[]) == expected, name);
    foreach (i; 0 .. expected)
        row(i, rows[i]);
    import std.stdio;
    writeln(name, ": ", expected, " networks, empty, short, exact and large buffers agree");
}
'''
src={}
src['bl618']=common+block(bl6,'struct ScanItem')+'struct ScanOutput { WifiScanResult[] rows; size_t used; }\n'+block(bl6,'size_t wifi_hw_scan_get_results')+block(bl6,'extern(C) void scan_item(')+'''
__gshared ScanItem[] items;
extern(C) int wifi_mgmr_scan_ap_all(void* context, void*, typeof(&scan_item) each) { foreach (ref i; items) each(context, null, &i); return 0; }
'''+check+'''
void main()
{
    check("BL618", 0, null);
    foreach (i; 0 .. 7)
    {
        ScanItem item;
        item.length = i == 1 ? 33 : i == 2 ? -1 : 3;    // neither can be a name
        item.auth = i == 4 ? 8 : 3;                     // no such mode
        item.channel = cast(ubyte)(i + 1);
        item.ssid[0 .. 3] = "net";
        item.bssid[5] = cast(ubyte)i;
        items ~= item;
    }
    static immutable ubyte[4] good = [0, 3, 5, 6];
    check("BL618", 4, (i, ref r) { assert(r.bssid[5] == good[i] && r.channel == good[i] + 1 && r.ssid == "net" && r.auth == WifiAuth.wpa2_psk); });
}
'''
src['bl808']=common+'__gshared WifiScanResult[16] _scan_results;\n__gshared size_t _scan_results_count;\n'+block(bl8,'size_t wifi_hw_scan_get_results')+check+'''
void main()
{
    check("BL808", 0, null);
    foreach (i, ref r; _scan_results) { r.bssid[5] = cast(ubyte)i; r.channel = cast(ubyte)(i + 1); }
    foreach (n; [1, 5, 16])
    {
        _scan_results_count = n;
        check("BL808", n, (i, ref r) { assert(r.bssid[5] == i && r.channel == i + 1); });
    }
}
'''
src['bk7231']=common+block(bk,'struct StaScanResult')+auths+'\n'+auth+'\n__gshared bool _open = true;\n'+block(bk,'size_t wifi_hw_scan_get_results',vendor)+'''
__gshared ubyte heard;
extern(C) ubyte bk_wlan_get_scan_ap_result_numbers() => heard;
extern(C) void bk_wlan_get_scan_ap_result(StaScanResult* table, ubyte count)
{
    assert(count && count <= heard && count <= 8);
    foreach (i; 0 .. count)
    {
        table[i] = StaScanResult.init;
        table[i].ssid[] = 0;
        table[i].ssid[0 .. 3] = "net";
        table[i].bssid[5] = cast(ubyte)i;
        table[i].channel = cast(char)(i + 1);
        table[i].level = -40;
        table[i].security = 4;
    }
}
'''+check+'''
void main()
{
    foreach (n; [0, 1, 5, 8, 12])
    {
        heard = cast(ubyte)n;
        check("BK7231 vendor", n > 8 ? 8 : n, (i, ref r) { assert(r.bssid[5] == i && r.channel == i + 1 && r.rssi == -40 && r.ssid == "net" && r.auth == WifiAuth.wpa2_psk); });
    }
    _open = false;
    check("BK7231 vendor closed", 0, null);
}
'''
# Built elsewhere: the repository's ldc2.conf leaves out the D runtime.
with tempfile.TemporaryDirectory() as d:
    for n,t in src.items():
        open(d+'/'+n+'_results.d','w').write('module '+n+'_results;\n'+t)
        subprocess.check_call(['ldc2','-g',n+'_results.d'],cwd=d);subprocess.check_call([d+'/'+n+'_results'])
