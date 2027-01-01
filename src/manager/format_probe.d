module manager.format_probe;

import urt.log;

import manager.console.session : Session;

nothrow @nogc:

extern(C) __gshared uint probe_select = 0;

extern(C) void probe_calls(Session s, ubyte a, short b, uint c, int d, const(char)[] t)
{
    switch (probe_select)
    {
        case 1: return probe_f1(s, a, b, c, d, t);
        case 2: return probe_f2(s, a, b, c, d, t);
        case 3: return probe_f3(s, a, b, c, d, t);
        case 4: return probe_f4(s, a, b, c, d, t);
        case 5: return probe_f4_again(s, a, b, c, d, t);
        case 6: return probe_line3(s, a, b, c, d, t);
        case 7: return probe_log1(s, a, b, c, d, t);
        case 8: return probe_log2(s, a, b, c, d, t);
        case 9: return probe_log3(s, a, b, c, d, t);
        case 10: return probe_log4(s, a, b, c, d, t);
        case 11: return probe_log4_again(s, a, b, c, d, t);
        case 12: return probe_logc3(s, a, b, c, d, t);
        default: return;
    }
}

extern(C): pragma(inline, false):

void probe_f1(Session s, ubyte a, short b, uint c, int d, const(char)[] t) { s.writef("f1 {0}\n", b); }
void probe_f2(Session s, ubyte a, short b, uint c, int d, const(char)[] t) { s.writef("f2 {0} {1}\n", a, b); }
void probe_f3(Session s, ubyte a, short b, uint c, int d, const(char)[] t) { s.writef("f3 {0} {1} {2}\n", t, a, d); }
void probe_f4(Session s, ubyte a, short b, uint c, int d, const(char)[] t) { s.writef("f4 {0} {1} {2} {3}\n", t, b, a, c); }
void probe_f4_again(Session s, ubyte a, short b, uint c, int d, const(char)[] t) { s.writef("again {3} {2} {1} {0}\n", t, b, a, c); }
void probe_line3(Session s, ubyte a, short b, uint c, int d, const(char)[] t) { s.write_line("line ", t, " ", a, " ", d); }
void probe_log1(Session s, ubyte a, short b, uint c, int d, const(char)[] t) { log_infof("probe", "l1 {0}", b); }
void probe_log2(Session s, ubyte a, short b, uint c, int d, const(char)[] t) { log_infof("probe", "l2 {0} {1}", a, b); }
void probe_log3(Session s, ubyte a, short b, uint c, int d, const(char)[] t) { log_infof("probe", "l3 {0} {1} {2}", t, a, d); }
void probe_log4(Session s, ubyte a, short b, uint c, int d, const(char)[] t) { log_infof("probe", "l4 {0} {1} {2} {3}", t, b, a, c); }
void probe_log4_again(Session s, ubyte a, short b, uint c, int d, const(char)[] t) { log_infof("probe", "again {3} {2} {1} {0}", t, b, a, c); }
void probe_logc3(Session s, ubyte a, short b, uint c, int d, const(char)[] t) { log_info("probe", "lc ", t, " ", a, " ", d); }
